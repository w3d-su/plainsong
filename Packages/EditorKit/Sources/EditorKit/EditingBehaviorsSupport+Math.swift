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
        var accepted = false
        let observer = NotificationCenter.default.addObserver(
            forName: STTextView.textWillChangeNotification, object: textView, queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                guard !accepted else { return }
                accepted = true
                // End typing before opening our group, or STTextView will close ours instead.
                textView.breakUndoCoalescing()
                undoManager?.beginUndoGrouping()
            }
        }
        textView.insertText(edit.replacementString, replacementRange: edit.replacementRange)
        NotificationCenter.default.removeObserver(observer)
        guard accepted else { return }
        // Key dispatch can start another typing group inside the command.
        textView.breakUndoCoalescing()
        registerMathCommandSelectionRedo(edit.newSelection, on: textView)
        undoManager?.endUndoGrouping()
        textView.textSelection = edit.newSelection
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
