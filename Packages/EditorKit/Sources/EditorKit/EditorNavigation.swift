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
    public let id: UInt64
    public let documentIdentity: EditorDocumentIdentity
    public let selection: NSRange
    public let shouldFocusEditor: Bool

    public init(
        id: UInt64,
        documentIdentity: EditorDocumentIdentity,
        selection: NSRange,
        shouldFocusEditor: Bool = true
    ) {
        self.id = id
        self.documentIdentity = documentIdentity
        self.selection = selection
        self.shouldFocusEditor = shouldFocusEditor
    }
}

/// Monotonic editor navigation command sharing one ID domain with cancellations.
public enum EditorNavigationCommand: Identifiable, Equatable, Sendable {
    case navigate(EditorNavigationRequest)
    case cancel(id: UInt64)

    public var id: UInt64 {
        switch self {
        case let .navigate(request): request.id
        case let .cancel(id): id
        }
    }
}

struct EditorNavigationContext {
    let documentIdentity: EditorDocumentIdentity?
    let isDocumentTextInstalled: Bool
    let documentTextUTF16Length: Int
    let hasMarkedText: Bool
    let isAttached: Bool
}

enum EditorNavigationPendingReason: Equatable {
    case documentMismatch, markedText, documentTextNotInstalled, notAttached
}

enum EditorNavigationDecision: Equatable {
    case noRequest
    case pending(EditorNavigationPendingReason)
    case rejected(EditorNavigationRequest)
    case ready(EditorNavigationRequest)
}

enum EditorNavigationCommandObservation: Equatable {
    case ignored, acceptedNavigation, acceptedCancellation
}

/// Keeps request ordering and range validation independent from AppKit effects.
struct EditorNavigationStateMachine {
    private(set) var highestObservedCommandID: UInt64?
    private(set) var pendingRequest: EditorNavigationRequest?
    private(set) var lastHandledRequestID: UInt64?
    private(set) var lastRejectedRequestID: UInt64?
    private(set) var lastCancellationID: UInt64?

    @discardableResult
    mutating func observe(_ command: EditorNavigationCommand?) -> EditorNavigationCommandObservation {
        guard let command else { return .ignored }
        if let highestObservedCommandID, command.id <= highestObservedCommandID { return .ignored }
        highestObservedCommandID = command.id
        switch command {
        case let .navigate(request):
            pendingRequest = request
            return .acceptedNavigation
        case let .cancel(id):
            pendingRequest = nil
            lastCancellationID = id
            return .acceptedCancellation
        }
    }

    mutating func nextDecision(in context: EditorNavigationContext) -> EditorNavigationDecision {
        guard let request = pendingRequest else { return .noRequest }
        guard request.selection.fits(inUTF16Length: .max) else {
            pendingRequest = nil; lastRejectedRequestID = request.id; return .rejected(request)
        }
        guard request.documentIdentity == context.documentIdentity else { return .pending(.documentMismatch) }
        guard !context.hasMarkedText else { return .pending(.markedText) }
        guard context.isDocumentTextInstalled else { return .pending(.documentTextNotInstalled) }
        guard request.selection.fits(inUTF16Length: context.documentTextUTF16Length) else {
            pendingRequest = nil; lastRejectedRequestID = request.id; return .rejected(request)
        }
        guard context.isAttached else { return .pending(.notAttached) }
        return .ready(request)
    }

    mutating func markHandled(_ request: EditorNavigationRequest) {
        guard pendingRequest == request else { return }
        pendingRequest = nil
        lastHandledRequestID = request.id
    }
}

@MainActor
struct EditorNavigationEffects {
    let applySelection: (NSRange) -> Bool
    let scrollRangeToVisible: (NSRange) -> Void
    let focusEditor: () -> Bool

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
        in textView: STTextView,
        schedulesRetry: Bool = true
    ) -> EditorNavigationDecision {
        guard !isApplyingNavigation else { return .noRequest }
        let hasMarkedText = textView.hasMarkedText()
        var isInstalled = false
        var utf16Length = 0
        if let request = navigationState.pendingRequest,
           request.documentIdentity == currentDocumentIdentity,
           isPreparedDocumentInstalled,
           !hasMarkedText,
           canProveCurrentInstalledSource() || nativeTextMatches(textView, text),
           let storage = MarkdownTextView.textStorage(of: textView)
        {
            isInstalled = true
            utf16Length = storage.length
        }
        let window = textView.window
        let isAttached = window != nil && textView.enclosingScrollView?.window === window
            && textView.acceptsFirstResponder && textView.isSelectable
        let decision = navigationState.nextDecision(in: EditorNavigationContext(
            documentIdentity: currentDocumentIdentity,
            isDocumentTextInstalled: isInstalled,
            documentTextUTF16Length: utf16Length,
            hasMarkedText: hasMarkedText,
            isAttached: isAttached
        ))
        switch decision {
        case let .ready(request):
            if performNavigation(request, in: textView) {
                navigationState.markHandled(request)
                cancelPendingNavigationTasks()
                if let markdownTextView = textView as? MarkdownSTTextView,
                   highlightConfiguration?.developmentPresentation.enablesInlineFoldReveal == true
                {
                    scheduleDirectHighlight(in: markdownTextView)
                }
            } else if schedulesRetry {
                scheduleNavigationRetry(for: request, in: textView)
            }
        case .rejected:
            cancelPendingNavigationTasks()
        case .noRequest, .pending:
            break
        }
        return decision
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
            guard !Task.isCancelled, let self, let textView else { return }
            navigationInputDeferralTask = nil
            _ = applyPendingNavigationIfPossible(in: textView)
        }
    }

    private func performNavigation(_ request: EditorNavigationRequest, in textView: STTextView) -> Bool {
        guard let window = textView.window, textView.enclosingScrollView?.window === window,
              textView.acceptsFirstResponder, textView.isSelectable
        else { return false }

        let originalSelection = textView.selectedRange()
        let clipView = textView.enclosingScrollView?.contentView
        let originalOrigin = clipView?.bounds.origin
        let previousUpdating = isUpdating
        let undoManager = textView.undoManager
        let restoreUndo = undoManager?.isUndoRegistrationEnabled == true
        var completed = false

        isApplyingNavigation = true
        isUpdating = true
        if restoreUndo { undoManager?.disableUndoRegistration() }
        defer {
            if restoreUndo { undoManager?.enableUndoRegistration() }
            if !completed {
                textView.textSelection = originalSelection
                if let clipView, let originalOrigin, clipView.bounds.origin != originalOrigin {
                    clipView.scroll(to: originalOrigin)
                    textView.enclosingScrollView?.reflectScrolledClipView(clipView)
                }
            }
            isUpdating = previousUpdating
            isApplyingNavigation = false
        }

        let previousFocus = Self.focusOwner(of: window.firstResponder)
        guard navigationEffects(for: textView, window: window).perform(
            selection: request.selection, shouldFocusEditor: request.shouldFocusEditor
        ) else { return false }
        scrollProxy?.emitNavigationLine(
            containingUTF16Offset: request.selection.location, documentIdentity: request.documentIdentity, in: textView
        )
        if !request.shouldFocusEditor { restoreFocusOwner(previousFocus, in: window, editor: textView) }
        publishAppliedSelection(request.selection)
        #if DEBUG
            Task { @MainActor in
                EditorNavigationDebugProbe.shared.publish(
                    documentIdentity: request.documentIdentity, selection: request.selection
                )
            }
        #endif
        completed = true
        return true
    }

    static func focusOwner(of responder: NSResponder?) -> NSResponder? {
        guard let textView = responder as? NSTextView, textView.isFieldEditor else { return responder }
        return (textView.delegate as? NSResponder) ?? textView.superview ?? responder
    }

    func restoreFocusOwner(_ owner: NSResponder?, in window: NSWindow, editor textView: STTextView) {
        guard let owner, owner !== textView, !Self.holdsFocus(owner, in: window) else { return }
        _ = window.makeFirstResponder(owner)
    }

    private static func holdsFocus(_ owner: NSResponder, in window: NSWindow) -> Bool {
        if window.firstResponder === owner { return true }
        guard let control = owner as? NSControl, let editor = control.currentEditor() else { return false }
        return window.firstResponder === editor
    }

    private func navigationEffects(for textView: STTextView, window: NSWindow) -> EditorNavigationEffects {
        EditorNavigationEffects(
            applySelection: { selection in
                textView.textSelection = selection
                let applied = textView.selectedRange()
                textView.needsDisplay = true
                textView.needsLayout = true
                return applied == selection
            },
            scrollRangeToVisible: { textView.scrollRangeToVisible($0) },
            focusEditor: {
                window.firstResponder === textView
                    || (window.makeFirstResponder(textView) && window.firstResponder === textView)
            }
        )
    }

    private func scheduleNavigationRetry(for request: EditorNavigationRequest, in textView: STTextView) {
        navigationRetryTask?.cancel()
        navigationRetryTask = Task { @MainActor [weak self, weak textView] in
            defer { if self?.navigationState.pendingRequest == request { self?.navigationRetryTask = nil } }
            for _ in 0 ..< 16 {
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
                guard let self, let textView, navigationState.pendingRequest == request else { return }
                _ = applyPendingNavigationIfPossible(in: textView, schedulesRetry: false)
                if navigationState.pendingRequest != request { return }
            }
            self?.navigationRetryTask = nil
        }
    }
}

#if DEBUG
    @MainActor
    final class EditorNavigationDebugProbe: ObservableObject {
        struct Observation: Equatable {
            let documentIdentity: EditorDocumentIdentity
            let selection: NSRange
        }

        static let shared = EditorNavigationDebugProbe()
        @Published private(set) var observation: Observation?

        func publish(documentIdentity: EditorDocumentIdentity, selection: NSRange) {
            observation = Observation(documentIdentity: documentIdentity, selection: selection)
        }
    }
#endif
