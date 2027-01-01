import AppKit
import Foundation
import MarkdownCore
import STTextView
#if DEBUG
    import Combine
#endif

/// Opaque identity for the document currently rendered by an editor instance.
public struct EditorDocumentIdentity: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) {
        self.rawValue = rawValue
    }
}

/// A monotonic request to select an exact raw UTF-16 range in one document.
public struct EditorNavigationRequest: Identifiable, Equatable, Sendable {
    public let id: UInt64, documentIdentity: EditorDocumentIdentity, selection: NSRange, shouldFocusEditor: Bool
    public init(
        id: UInt64, documentIdentity: EditorDocumentIdentity, selection: NSRange, shouldFocusEditor: Bool = true
    ) {
        self.id = id; self.documentIdentity = documentIdentity
        self.selection = selection; self.shouldFocusEditor = shouldFocusEditor
    }
}

/// Monotonic editor navigation command sharing one ID domain with cancellations.
public enum EditorNavigationCommand: Identifiable, Equatable, Sendable {
    case navigate(EditorNavigationRequest), cancel(id: UInt64)
    public var id: UInt64 {
        switch self {
        case let .navigate(req): req.id
        case let .cancel(id): id
        }
    }
}

/// Applied UTF-16 selection together with the document revision it belongs to.
public struct EditorAppliedSelection: Equatable, Sendable {
    public let documentIdentity: EditorDocumentIdentity?, sourceRevision: Int?
    public let isDocumentInstalled: Bool, range: NSRange
    public init(
        documentIdentity: EditorDocumentIdentity?, sourceRevision: Int?, isDocumentInstalled: Bool, range: NSRange
    ) {
        self.documentIdentity = documentIdentity; self.sourceRevision = sourceRevision
        self.isDocumentInstalled = isDocumentInstalled; self.range = range
    }
}

@MainActor
extension NSView {
    var firstPlainsongEditorView: NSView? {
        accessibilityIdentifier() == EditorAccessibility.textViewIdentifier
            ? self : subviews.lazy.compactMap(\.firstPlainsongEditorView).first
    }
}

/// App-facing selection & focus probe keeping concrete STTextView types inside EditorKit.
@MainActor
public enum EditorSelectionProbe {
    static var keyWindowOverrideForTesting: (() -> NSWindow?)?

    public static func keyWindowEditorSelection() -> NSRange? {
        (keyWindowOverrideForTesting?() ?? NSApp.keyWindow).flatMap(editorSelection(in:))
    }

    public static func keyWindowAppliedEditorSelection() -> EditorAppliedSelection? {
        (keyWindowOverrideForTesting?() ?? NSApp.keyWindow).flatMap(appliedEditorSelection(in:))
    }

    public static func keyWindowHasEditorFocus() -> Bool {
        (keyWindowOverrideForTesting?() ?? NSApp.keyWindow).map(hasEditorFocus(in:)) ?? false
    }

    public static func keyWindowEditorTextView() -> NSView? {
        (keyWindowOverrideForTesting?() ?? NSApp.keyWindow).flatMap(editorTextView(focusedIn:))
    }

    public static func hasEditorFocus(in window: NSWindow) -> Bool {
        editorTextView(focusedIn: window) != nil
    }

    static func editorSelection(in window: NSWindow) -> NSRange? {
        focusedSTTextView(in: window)?.selectedRange()
    }

    static func appliedEditorSelection(in window: NSWindow) -> EditorAppliedSelection? {
        guard let editor = window.contentView?.firstPlainsongEditorView as? STTextView else { return nil }
        let coord = editor.textDelegate as? MarkdownTextViewCoordinator
        return EditorAppliedSelection(
            documentIdentity: coord?.currentDocumentIdentity,
            sourceRevision: coord?.currentInstalledSourceSnapshot?.revision,
            isDocumentInstalled: coord?.isPreparedDocumentInstalled ?? false, range: editor.selectedRange()
        )
    }

    static func visibleTextRange(in window: NSWindow) -> NSRange? {
        (window.contentView?.firstPlainsongEditorView as? STTextView).flatMap(MarkdownTextView.visibleTextRange(of:))
    }

    public static func editorTextView(focusedIn window: NSWindow) -> NSView? {
        if let tv = focusedSTTextView(in: window) { return tv }
        let id = EditorAccessibility.textViewIdentifier
        guard let first = window.firstResponder else { return nil }
        if let tv = first as? NSTextView, let sup = tv.superview,
           let hit = sequence(first: sup, next: \.superview).first(where: { $0.accessibilityIdentifier() == id })
        { return hit }
        return (first as? NSView).flatMap { $0.accessibilityIdentifier() == id ? $0 : nil }
    }

    private static func focusedSTTextView(in window: NSWindow) -> STTextView? {
        guard let first = window.firstResponder else { return nil }
        let id = EditorAccessibility.textViewIdentifier
        if let tv = first as? STTextView, tv.accessibilityIdentifier() == id { return tv }
        if let tv = first as? NSTextView, let doc = tv.enclosingScrollView?.documentView as? STTextView,
           doc.accessibilityIdentifier() == id { return doc }
        return nil
    }
}

@MainActor
enum EditorPerformanceProbe {
    struct TypingHotPathResult: Equatable {
        let iterations: Int, maxLatencyMilliseconds: Double, nativeInputMismatches: Int
    }

    struct VisibleRangeHighlightUpdateResult: Equatable {
        let elapsedMilliseconds: Double, highlightedRange: NSRange
        let didApplyHighlight: Bool, selectionAfterApply: NSRange
    }

    enum ProbeError: Error { case failedToEnableWYSIWYGZeroWidthFolding, missingTextRange, missingTextView }

    static func measureTypingHotPath(
        fixtureText: String, fileKind: FileKind, replacementString: String,
        expectedNativeInput: Bool, iterations: Int, fixturePrefix: String = ""
    ) throws -> TypingHotPathResult {
        try autoreleasepool {
            let tv = MarkdownSTTextView(frame: .zero); tv.text = fixturePrefix + fixtureText
            tv.textSelection = NSRange(0, 0); defer { tv.text = "" }
            guard let range = NSTextRange(tv.selectedRange(), in: tv.textContentManager)
            else { throw ProbeError.missingTextRange }
            let guardState = EditingBehaviorGuard(); var maxMs = 0.0, mismatches = 0
            for _ in 0 ..< iterations {
                let start = CFAbsoluteTimeGetCurrent()
                let allow = EditingBehaviorsSupport.handleProposedChange(
                    in: tv, affectedRange: range, replacementString: replacementString,
                    fileKind: fileKind, editingGuard: guardState
                )
                maxMs = max(maxMs, (CFAbsoluteTimeGetCurrent() - start) * 1000)
                if allow != expectedNativeInput { mismatches += 1 }
            }
            return .init(iterations: iterations, maxLatencyMilliseconds: maxMs, nativeInputMismatches: mismatches)
        }
    }

    static func measureVisibleRangeHighlightUpdate(
        fixtureText: String, fileKind: FileKind, visibleRange: NSRange, editLocation: Int, insertion: String,
        developmentPresentation: MarkdownEditorDevelopmentPresentation = .source,
        highlightService: MarkdownHighlightService = MarkdownHighlightService()
    ) async throws -> VisibleRangeHighlightUpdateResult {
        struct Setup { let edited: String, len: Int, sel: NSRange, scroll: NSScrollView, tv: MarkdownSTTextView }
        var setup: Setup? = try autoreleasepool {
            let ns = fixtureText as NSString, edit = NSRange(editLocation, 0).clamped(toLength: ns.length)
            let edited = ns.replacingCharacters(in: edit, with: insertion), len = (edited as NSString).length
            let sel = NSRange(edit.location + (insertion as NSString).length, 0).clamped(toLength: len)
            let scroll = MarkdownSTTextView.scrollableTextView()
            scroll.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
            guard let tv = scroll.documentView as? MarkdownSTTextView else { throw ProbeError.missingTextView }
            tv.frame = scroll.bounds; tv.text = edited; tv.textSelection = sel
            if developmentPresentation.enablesInlineFoldReveal, !tv.setWYSIWYGZeroWidthFoldingEnabled(true) {
                throw ProbeError.failedToEnableWYSIWYGZeroWidthFolding
            }
            scroll.layoutSubtreeIfNeeded(); return Setup(edited: edited, len: len, sel: sel, scroll: scroll, tv: tv)
        }
        let start = DispatchTime.now().uptimeNanoseconds, hl = MarkdownSyntaxHighlighter.self
        let res = await highlightService.highlight(
            setup!.edited, fileKind: fileKind, visibleRange: visibleRange.clamped(toLength: setup!.len),
            theme: .standard, fontName: hl.systemMonospacedFontName, fontSize: hl.defaultFont.pointSize,
            developmentPresentation: developmentPresentation, selection: setup!.sel
        )
        return autoreleasepool {
            let current = setup!; setup = nil
            let didApply = MarkdownTextView.applyHighlightedText(
                HighlightedText(revision: 1, result: res),
                to: current.tv
            )
            current.scroll.displayIfNeeded()
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            let selAfter = current.tv.selectedRange(); current.tv.text = ""; current.scroll.documentView = nil
            return .init(elapsedMilliseconds: ms, highlightedRange: res.range,
                         didApplyHighlight: didApply, selectionAfterApply: selAfter)
        }
    }

    static func paintEditor(text: String, frame: NSRect = NSRect(x: 0, y: 0, width: 1200, height: 800)) throws {
        try autoreleasepool {
            let scroll = MarkdownSTTextView.scrollableTextView(); scroll.frame = frame
            guard let tv = scroll.documentView as? MarkdownSTTextView else { throw ProbeError.missingTextView }
            tv.frame = scroll.bounds; tv.text = text; scroll.layoutSubtreeIfNeeded(); scroll.displayIfNeeded()
            tv.text = ""; scroll.documentView = nil
        }
    }
}

struct EditorNavigationContext {
    let documentIdentity: EditorDocumentIdentity?
    let isDocumentTextInstalled: Bool, documentTextUTF16Length: Int, hasMarkedText, isAttached: Bool
}

enum EditorNavigationPendingReason: Equatable { case documentMismatch, markedText, documentTextNotInstalled,
                                                     notAttached
}

enum EditorNavigationDecision: Equatable {
    case noRequest, pending(EditorNavigationPendingReason), rejected(EditorNavigationRequest),
         ready(EditorNavigationRequest)
}

enum EditorNavigationCommandObservation: Equatable { case ignored, acceptedNavigation, acceptedCancellation }

/// Keeps request ordering and range validation independent from AppKit effects.
struct EditorNavigationStateMachine {
    private(set) var highestObservedCommandID: UInt64?, pendingRequest: EditorNavigationRequest?
    private(set) var lastHandledRequestID, lastRejectedRequestID, lastCancellationID: UInt64?

    @discardableResult
    mutating func observe(_ command: EditorNavigationCommand?) -> EditorNavigationCommandObservation {
        guard let command else { return .ignored }
        if let high = highestObservedCommandID, command.id <= high { return .ignored }
        highestObservedCommandID = command.id
        switch command {
        case let .navigate(req): pendingRequest = req; return .acceptedNavigation
        case let .cancel(id): pendingRequest = nil; lastCancellationID = id; return .acceptedCancellation
        }
    }

    mutating func nextDecision(in context: EditorNavigationContext) -> EditorNavigationDecision {
        guard let req = pendingRequest else { return .noRequest }
        guard req.selection.fits(inUTF16Length: .max) else {
            pendingRequest = nil; lastRejectedRequestID = req.id; return .rejected(req)
        }
        guard req.documentIdentity == context.documentIdentity else { return .pending(.documentMismatch) }
        guard !context.hasMarkedText else { return .pending(.markedText) }
        guard context.isDocumentTextInstalled else { return .pending(.documentTextNotInstalled) }
        guard req.selection.fits(inUTF16Length: context.documentTextUTF16Length) else {
            pendingRequest = nil; lastRejectedRequestID = req.id; return .rejected(req)
        }
        return context.isAttached ? .ready(req) : .pending(.notAttached)
    }

    mutating func markHandled(_ request: EditorNavigationRequest) {
        if pendingRequest == request { pendingRequest = nil; lastHandledRequestID = request.id }
    }
}

@MainActor
struct EditorNavigationEffects {
    let applySelection: (NSRange) -> Bool, scrollRangeToVisible: (NSRange) -> Void, focusEditor: () -> Bool
    func perform(selection: NSRange, shouldFocusEditor: Bool = true) -> Bool {
        guard applySelection(selection) else { return false }
        scrollRangeToVisible(selection); return shouldFocusEditor ? focusEditor() : true
    }
}

@MainActor
extension MarkdownTextViewCoordinator {
    func observeNavigationCommand(_ command: EditorNavigationCommand?) {
        if navigationState.observe(command) != .ignored { cancelPendingNavigationTasks() }
    }

    @discardableResult
    func applyPendingNavigationIfPossible(
        in textView: STTextView, schedulesRetry: Bool = true
    ) -> EditorNavigationDecision {
        guard !isApplyingNavigation else { return .noRequest }
        let hasMarked = textView.hasMarkedText()
        let len: Int? = if let req = navigationState.pendingRequest, req.documentIdentity == currentDocumentIdentity,
                           isPreparedDocumentInstalled, !hasMarked,
                           canProveCurrentInstalledSource() || nativeTextMatches(textView, text)
        { MarkdownTextView.textStorage(of: textView)?.length } else { nil }
        let attached = textView.window != nil && textView.enclosingScrollView?.window === textView.window
            && textView.acceptsFirstResponder && textView.isSelectable
        let dec = navigationState.nextDecision(in: .init(
            documentIdentity: currentDocumentIdentity, isDocumentTextInstalled: len != nil,
            documentTextUTF16Length: len ?? 0, hasMarkedText: hasMarked, isAttached: attached
        ))
        switch dec {
        case let .ready(req):
            if performNavigation(req, in: textView) {
                navigationState.markHandled(req); cancelPendingNavigationTasks()
                if let tv = textView as? MarkdownSTTextView,
                   highlightConfiguration?.developmentPresentation.enablesInlineFoldReveal == true
                { scheduleDirectHighlight(in: tv) }
            } else if schedulesRetry { scheduleNavigationRetry(for: req, in: textView) }
        case .rejected: cancelPendingNavigationTasks()
        case .noRequest, .pending: break
        }
        return dec
    }

    func cancelPendingNavigationTasks() {
        navigationRetryTask?.cancel(); navigationRetryTask = nil
        navigationInputDeferralTask?.cancel(); navigationInputDeferralTask = nil
    }

    func schedulePendingNavigationAfterInput(in textView: STTextView) {
        guard navigationState.pendingRequest != nil else { return }
        navigationInputDeferralTask?.cancel()
        navigationInputDeferralTask = Task { @MainActor [weak self, weak textView] in
            await Task.yield()
            guard !Task.isCancelled, let self, let tv = textView else { return }
            navigationInputDeferralTask = nil; _ = applyPendingNavigationIfPossible(in: tv)
        }
    }

    private func scheduleNavigationRetry(for request: EditorNavigationRequest, in textView: STTextView) {
        navigationRetryTask?.cancel()
        navigationRetryTask = Task { @MainActor [weak self, weak textView] in
            defer { if self?.navigationState.pendingRequest == request { self?.navigationRetryTask = nil } }
            for _ in 0 ..< 16 {
                guard await (try? Task.sleep(nanoseconds: 50_000_000)) != nil,
                      let self, let tv = textView, navigationState.pendingRequest == request else { return }
                _ = applyPendingNavigationIfPossible(in: tv, schedulesRetry: false)
                if navigationState.pendingRequest != request { return }
            }
            self?.navigationRetryTask = nil
        }
    }

    private func performNavigation(_ request: EditorNavigationRequest, in textView: STTextView) -> Bool {
        guard let win = textView.window, textView.enclosingScrollView?.window === win,
              textView.acceptsFirstResponder, textView.isSelectable else { return false }
        let origSel = textView.selectedRange(), clip = textView.enclosingScrollView?.contentView
        let origOrigin = clip?.bounds.origin, prevUpdating = isUpdating
        let mgr = textView.undoManager, restoreUndo = mgr?.isUndoRegistrationEnabled == true
        var completed = false; isApplyingNavigation = true; isUpdating = true
        if restoreUndo { mgr?.disableUndoRegistration() }
        defer {
            if restoreUndo { mgr?.enableUndoRegistration() }
            if !completed {
                textView.textSelection = origSel
                if let clip, let origOrigin, clip.bounds.origin != origOrigin {
                    clip.scroll(to: origOrigin); textView.enclosingScrollView?.reflectScrolledClipView(clip)
                }
            }
            isUpdating = prevUpdating; isApplyingNavigation = false
        }
        let prevFocus = Self.focusOwner(of: win.firstResponder), sel = request.selection, doc = request.documentIdentity
        let effects = EditorNavigationEffects(
            applySelection: { rng in
                textView.textSelection = rng; textView.needsDisplay = true; textView.needsLayout = true
                return textView.selectedRange() == rng
            },
            scrollRangeToVisible: { textView.scrollRangeToVisible($0) },
            focusEditor: {
                win.firstResponder === textView || (win.makeFirstResponder(textView) && win.firstResponder === textView)
            }
        )
        guard effects.perform(selection: sel, shouldFocusEditor: request.shouldFocusEditor) else { return false }
        scrollProxy?.emitNavigationLine(containingUTF16Offset: sel.location, documentIdentity: doc, in: textView)
        if !request.shouldFocusEditor { restoreFocusOwner(prevFocus, in: win, editor: textView) }
        publishAppliedSelection(sel)
        #if DEBUG
            let obs = EditorNavigationDebugProbe.Observation(documentIdentity: doc, selection: sel)
            Task { @MainActor in EditorNavigationDebugProbe.shared.observation = obs }
        #endif
        completed = true; return true
    }

    static func focusOwner(of responder: NSResponder?) -> NSResponder? {
        guard let tv = responder as? NSTextView, tv.isFieldEditor else { return responder }
        return (tv.delegate as? NSResponder) ?? tv.superview ?? responder
    }

    func restoreFocusOwner(_ owner: NSResponder?, in window: NSWindow, editor textView: STTextView) {
        guard let owner, owner !== textView, window.firstResponder !== owner else { return }
        if let ed = (owner as? NSControl)?.currentEditor(), window.firstResponder === ed { return }
        _ = window.makeFirstResponder(owner)
    }
}

#if DEBUG
    @MainActor
    final class EditorNavigationDebugProbe: ObservableObject {
        struct Observation: Equatable { let documentIdentity: EditorDocumentIdentity, selection: NSRange }
        static let shared = EditorNavigationDebugProbe()
        @Published var observation: Observation?
    }
#endif
