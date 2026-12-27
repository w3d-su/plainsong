import AppKit
import MarkdownCore
import STTextView

/// STTextView asks for rows synchronously only when TextKit has both an insertion
/// point and a segment frame. Keep prepared rows only for that call.
@MainActor
struct EditorCompletionPresentation {
    let kind: Completion.Kind
    var prepared: [any STCompletionItem]?
}

extension MarkdownSTTextView {
    var hasRequestedCompletion: Bool {
        completionPresentation != nil
    }

    var queuedCompletion: EditorCompletionRequest? {
        guard let coordinator = textDelegate as? MarkdownTextViewCoordinator,
              coordinator.completionTriggerTask != nil,
              coordinator.completionRequest?.textView === self else { return nil }
        return coordinator.completionRequest
    }

    override func complete(_ sender: Any?) {
        guard let coordinator = textDelegate as? MarkdownTextViewCoordinator else {
            cancelComplete(sender)
            return
        }
        coordinator.requestCompletion(in: self)
    }

    func presentCompletion(_ items: [any STCompletionItem], for request: EditorCompletionRequest) {
        guard let coordinator = textDelegate as? MarkdownTextViewCoordinator,
              coordinator.completionRequest === request else { return }
        guard window != nil, request.matches(self), let first = items.first as? MarkdownCompletionItem else {
            cancelComplete(nil)
            return
        }

        completionPresentation = EditorCompletionPresentation(
            kind: first.completion.kind,
            prepared: items
        )
        super.complete(nil)
        // A silent refusal also schedules STTextView's async fallback. Cancel
        // it before the next main-actor turn, without touching a newer request.
        if coordinator.completionRequest === request, completionPresentation?.prepared != nil || !isCompletionActive {
            cancelComplete(nil)
        }
    }

    override func cancelComplete(_ sender: Any?) {
        completionPresentation = nil
        (textDelegate as? MarkdownTextViewCoordinator)?.invalidateCompletionItems()
        super.cancelComplete(sender)
    }

    override var isEditable: Bool {
        didSet {
            if oldValue, !isEditable { cancelComplete(nil) }
        }
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { cancelComplete(nil) }
        return resigned
    }

    func observeCompletionWindow(_ window: NSWindow?) {
        // A move can replace the parent window without an intervening detach.
        if completionWindowObserver != nil || window == nil {
            cancelComplete(nil)
        }
        completionWindowObserver = nil
        guard let window else { return }
        completionWindowObserver = CoordinatorNotificationObserver(NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancelComplete(nil) }
        })
    }

    /// Escape closes the find bar when nothing more local owns it.
    ///
    /// Order matters and is deliberately conservative. An active IME composition and an open
    /// completion list are both *more* local than the find bar, so they keep `super`'s
    /// behaviour. Only when neither applies does the find hook get a chance, and when the hook
    /// declines (no bar open) `super` still runs — STTextView opens the completion list on
    /// Escape, and that must not regress.
    override func cancelOperation(_ sender: Any?) {
        guard !hasMarkedText(), !isCompletionActive else {
            super.cancelOperation(sender)
            return
        }
        if queuedCompletion != nil || (textDelegate as? MarkdownTextViewCoordinator)?.completionTask != nil {
            cancelComplete(sender)
            return
        }
        if EditorFindActionHooks.cancelFind?(window) == true {
            return
        }
        super.cancelOperation(sender)
    }
}

/// STTextView's local monitor consumes the key even when the delegate rejects
/// a stale row. During a refresh, route the command to the focused editor once.
@MainActor
final class EditorCompletionViewController: STCompletionViewController {
    weak var editor: STTextView?

    override func insertNewline(_ sender: Any?) {
        if let editor = dismissRows(onlyIfStale: true) {
            editor.insertNewline(sender)
        } else {
            super.insertNewline(sender)
        }
    }

    override func insertTab(_ sender: Any?) {
        if let editor = dismissRows(onlyIfStale: true) {
            editor.insertTab(sender)
        } else {
            super.insertTab(sender)
        }
    }

    override func insertLineBreak(_ sender: Any?) {
        if let editor = dismissRows(onlyIfStale: true) {
            editor.insertLineBreak(sender)
        } else {
            super.insertLineBreak(sender)
        }
    }

    /// Option-Return and Option-Tab are editor commands even when the rows are current.
    override func insertNewlineIgnoringFieldEditor(_ sender: Any?) {
        dismissRows(onlyIfStale: false)?.insertNewlineIgnoringFieldEditor(sender)
    }

    override func insertTabIgnoringFieldEditor(_ sender: Any?) {
        dismissRows(onlyIfStale: false)?.insertTabIgnoringFieldEditor(sender)
    }

    private func dismissRows(onlyIfStale: Bool) -> STTextView? {
        guard let editor, let coordinator = editor.textDelegate as? MarkdownTextViewCoordinator,
              let row = items.first as? MarkdownCompletionItem,
              row.request.textView === editor, !onlyIfStale || row.request !== coordinator.completionRequest,
              editor.window != nil, EditorCompletionRequest.canComplete(in: editor) else { return nil }
        editor.cancelComplete(nil)
        return editor
    }
}
