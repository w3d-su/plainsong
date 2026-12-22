import AppKit
import MarkdownCore
import STTextView

/// Format-menu math commands: no-op detection for feedback and the redo-selection
/// fix-up that only these commands register (see
/// `apply(_:to:editingGuard:restoresSelectionOnRedo:)`).
extension EditingBehaviorsSupport {
    static func isMathCommand(_ command: MarkdownEditCommand) -> Bool {
        switch command {
        case .format(.insertInlineMath), .format(.insertDisplayMath):
            true
        default:
            false
        }
    }

    static func insertMath(_ edit: MarkdownEditResult, in textView: STTextView) {
        let undoManager = textView.undoManager.flatMap { $0.isUndoRegistrationEnabled ? $0 : nil }
        let previousSelection = textView.selectedRange()
        let previousLength = MarkdownTextView.textStorage(of: textView)?.length ?? 0
        var applied = false
        // App has accepted or refused the edit when this arrives, and STTextView registers
        // it afterwards. A refusal has restored the source, so it must not open a group.
        let observer = NotificationCenter.default.addObserver(
            forName: STTextView.textDidChangeNotification, object: textView, queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                guard !applied, holdsReplacement(edit, previousLength: previousLength, in: textView) else { return }
                applied = true
                // End typing before opening our group, or STTextView will close ours instead.
                textView.breakUndoCoalescing()
                undoManager?.beginUndoGrouping()
            }
        }
        textView.insertText(edit.replacementString, replacementRange: edit.replacementRange)
        NotificationCenter.default.removeObserver(observer)
        guard applied else {
            textView.textSelection = previousSelection.clamped(
                toLength: MarkdownTextView.textStorage(of: textView)?.length ?? 0
            )
            return
        }
        // Key dispatch can start another typing group inside the command.
        textView.breakUndoCoalescing()
        registerMathCommandSelectionRedo(edit.newSelection, on: textView)
        undoManager?.endUndoGrouping()
        textView.textSelection = edit.newSelection
    }

    /// Compares the length and the edited range, so the check does not grow with the document.
    private static func holdsReplacement(
        _ edit: MarkdownEditResult, previousLength: Int, in textView: STTextView
    ) -> Bool {
        let range = NSRange(
            location: edit.replacementRange.location,
            length: (edit.replacementString as NSString).length
        )
        guard let storage = MarkdownTextView.textStorage(of: textView),
              storage.length == previousLength - edit.replacementRange.length + range.length
        else { return false }
        return MarkdownTextViewCoordinator.storage(storage, holds: edit.replacementString, at: range)
    }

    /// Redo of a math insertion selects the whole inserted string. Re-register
    /// on both undo and redo so a later redo still restores `selection` after
    /// the text action, which runs first.
    private static func registerMathCommandSelectionRedo(
        _ selection: NSRange,
        on textView: STTextView
    ) {
        guard let undoManager = textView.undoManager, undoManager.isUndoRegistrationEnabled else { return }
        undoManager.registerUndo(withTarget: textView) { textView in
            MainActor.assumeIsolated {
                registerMathCommandSelectionRedo(selection, on: textView)
                guard textView.undoManager?.isRedoing == true else { return }
                textView.textSelection = selection
            }
        }
    }
}
