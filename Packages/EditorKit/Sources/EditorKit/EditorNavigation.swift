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
        self.id = id
        self.documentIdentity = documentIdentity
        self.selection = selection
        self.shouldFocusEditor = shouldFocusEditor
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
        self.documentIdentity = documentIdentity
        self.sourceRevision = sourceRevision
        self.isDocumentInstalled = isDocumentInstalled
        self.range = range
    }
}

struct EditorNavigationContext {
    let documentIdentity: EditorDocumentIdentity?
    let isDocumentTextInstalled: Bool, documentTextUTF16Length: Int, hasMarkedText, isAttached: Bool
}

enum EditorNavigationPendingReason: Equatable {
    case documentMismatch, markedText, documentTextNotInstalled, notAttached
}

enum EditorNavigationDecision: Equatable {
    case noRequest, pending(EditorNavigationPendingReason)
    case rejected(EditorNavigationRequest), ready(EditorNavigationRequest)
}

enum EditorNavigationCommandObservation: Equatable {
    case ignored, acceptedNavigation, acceptedCancellation
}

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
        case let .navigate(req):
            pendingRequest = req
            return .acceptedNavigation
        case let .cancel(id):
            pendingRequest = nil
            lastCancellationID = id
            return .acceptedCancellation
        }
    }

    mutating func nextDecision(in context: EditorNavigationContext) -> EditorNavigationDecision {
        guard let req = pendingRequest else { return .noRequest }
        guard req.selection.fits(inUTF16Length: .max) else {
            pendingRequest = nil
            lastRejectedRequestID = req.id
            return .rejected(req)
        }
        guard req.documentIdentity == context.documentIdentity else { return .pending(.documentMismatch) }
        guard !context.hasMarkedText else { return .pending(.markedText) }
        guard context.isDocumentTextInstalled else { return .pending(.documentTextNotInstalled) }
        guard req.selection.fits(inUTF16Length: context.documentTextUTF16Length) else {
            pendingRequest = nil
            lastRejectedRequestID = req.id
            return .rejected(req)
        }
        return context.isAttached ? .ready(req) : .pending(.notAttached)
    }

    mutating func markHandled(_ request: EditorNavigationRequest) {
        if pendingRequest == request {
            pendingRequest = nil
            lastHandledRequestID = request.id
        }
    }
}

/// Executes the required navigation effects in their contract order.
@MainActor
struct EditorNavigationEffects {
    let applySelection: (NSRange) -> Bool, scrollRangeToVisible: (NSRange) -> Void, focusEditor: () -> Bool
    func perform(selection: NSRange, shouldFocusEditor: Bool = true) -> Bool {
        guard applySelection(selection) else { return false }
        scrollRangeToVisible(selection)
        return shouldFocusEditor ? focusEditor() : true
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
                navigationState.markHandled(req)
                cancelPendingNavigationTasks()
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
        navigationRetryTask?.cancel()
        navigationRetryTask = nil
        navigationInputDeferralTask?.cancel()
        navigationInputDeferralTask = nil
    }

    func schedulePendingNavigationAfterInput(in textView: STTextView) {
        guard navigationState.pendingRequest != nil else { return }
        navigationInputDeferralTask?.cancel()
        navigationInputDeferralTask = Task { @MainActor [weak self, weak textView] in
            await Task.yield()
            guard !Task.isCancelled, let self, let tv = textView else { return }
            navigationInputDeferralTask = nil
            _ = applyPendingNavigationIfPossible(in: tv)
        }
    }

    private func scheduleNavigationRetry(for request: EditorNavigationRequest, in textView: STTextView) {
        navigationRetryTask?.cancel()
        navigationRetryTask = Task { @MainActor [weak self, weak textView] in
            defer { if self?.navigationState.pendingRequest == request { self?.navigationRetryTask = nil } }
            for _ in 0 ..< 60 {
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
        var completed = false
        isApplyingNavigation = true
        isUpdating = true
        if restoreUndo { mgr?.disableUndoRegistration() }
        defer {
            if restoreUndo { mgr?.enableUndoRegistration() }
            if !completed {
                textView.textSelection = origSel
                if let clip, let origOrigin, clip.bounds.origin != origOrigin {
                    clip.scroll(to: origOrigin)
                    textView.enclosingScrollView?.reflectScrolledClipView(clip)
                }
            }
            isUpdating = prevUpdating
            isApplyingNavigation = false
        }
        let prevFocus = Self.focusOwner(of: win.firstResponder)
        let effects = EditorNavigationEffects(
            applySelection: { sel in
                textView.textSelection = sel
                textView.needsDisplay = true
                textView.needsLayout = true
                return textView.selectedRange() == sel
            },
            scrollRangeToVisible: { textView.scrollRangeToVisible($0) },
            focusEditor: {
                win.firstResponder === textView || (win.makeFirstResponder(textView) && win.firstResponder === textView)
            }
        )
        let sel = request.selection, doc = request.documentIdentity
        guard effects.perform(selection: sel, shouldFocusEditor: request.shouldFocusEditor) else { return false }
        scrollProxy?.emitNavigationLine(containingUTF16Offset: sel.location, documentIdentity: doc, in: textView)
        if !request.shouldFocusEditor { restoreFocusOwner(prevFocus, in: win, editor: textView) }
        publishAppliedSelection(sel)
        #if DEBUG
            let obs = EditorNavigationDebugProbe.Observation(documentIdentity: doc, selection: sel)
            Task { @MainActor in EditorNavigationDebugProbe.shared.observation = obs }
        #endif
        completed = true
        return true
    }

    /// The control that owns focus, not the transient object holding it.
    ///
    /// A focused `NSTextField` is *not* the window's first responder — its **field editor**
    /// is, and AppKit unmounts that shared editor from the control the moment the control
    /// resigns. Restoring the field editor object itself would therefore aim at a detached
    /// editor and leave focus on the window, so capture the owning control and let AppKit
    /// re-install its editor on the way back.
    /// Internal for `@testable` coverage: the end-to-end navigation test cannot force this
    /// path, because STTextView does not claim first responder on every layout.
    static func focusOwner(of responder: NSResponder?) -> NSResponder? {
        guard let tv = responder as? NSTextView, tv.isFieldEditor else { return responder }
        return (tv.delegate as? NSResponder) ?? tv.superview ?? responder
    }

    /// Puts focus back where it was before a non-focusing navigation.
    ///
    /// Setting `textSelection` can make STTextView first responder on its own, which would
    /// steal typing from the find field mid-query. Restores only when the previous owner was
    /// something other than the editor and it no longer holds focus.
    func restoreFocusOwner(_ owner: NSResponder?, in window: NSWindow, editor textView: STTextView) {
        guard let owner, owner !== textView, window.firstResponder !== owner else { return }
        if let ctrl = owner as? NSControl, let ed = ctrl.currentEditor(), window.firstResponder === ed { return }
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
