import AppKit
import STTextView

/// Direct replacements bypass shouldChangeText. Check permission before reading the
/// selection or asking App for the writer. IME commits have their own insertText path.
extension MarkdownSTTextView {
    var canPerformDirectEdit: Bool {
        isEditable && !hasMarkedText()
    }

    var hasMultipleTextRanges: Bool {
        let selections = textLayoutManager.textSelections
        return selections.count > 1 || (selections.first?.textRanges.count ?? 0) > 1
    }

    /// Paste, text drops and Services arrive here. A refusal keeps the earlier history.
    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        var didRead = false
        let accepted = performDirectEdit { didRead = super.readSelection(from: pboard, type: type) }
        return accepted && didRead
    }

    override func yank(_ sender: Any?) {
        performDirectEdit { super.yank(sender) }
    }

    override func capitalizeWord(_ sender: Any?) {
        performDirectEdit { super.capitalizeWord(sender) }
    }

    override func lowercaseWord(_ sender: Any?) {
        performDirectEdit { super.lowercaseWord(sender) }
    }

    override func uppercaseWord(_ sender: Any?) {
        performDirectEdit { super.uppercaseWord(sender) }
    }

    @discardableResult
    func performDirectEdit(_ edit: () -> Void) -> Bool {
        guard canPerformDirectEdit else { return false }
        guard let coordinator = textDelegate as? MarkdownTextViewCoordinator else {
            inputUndo.perform(edit)
            return true
        }
        guard coordinator.multiRangeUndo == nil else { return false }
        if hasMultipleTextRanges {
            return coordinator.performMultiRangeEdit(in: self, edit)
        }
        return coordinator.performPreflightedTextMutation(in: self) {
            inputUndo.perform(edit)
        }
    }
}

/// Keyboard deletion computes its own replacement ranges. Let STTextView keep its
/// navigation and kill-ring semantics, including when one caret cannot delete.
extension MarkdownSTTextView {
    override func deleteBackward(_ sender: Any?) {
        performDeletion { super.deleteBackward(sender) }
    }

    override func deleteForward(_ sender: Any?) {
        performDeletion { super.deleteForward(sender) }
    }

    override func deleteBackwardByDecomposingPreviousCharacter(_ sender: Any?) {
        performDeletion { super.deleteBackwardByDecomposingPreviousCharacter(sender) }
    }

    override func deleteWordBackward(_ sender: Any?) {
        performDeletion { super.deleteWordBackward(sender) }
    }

    override func deleteWordForward(_ sender: Any?) {
        performDeletion { super.deleteWordForward(sender) }
    }

    override func deleteToBeginningOfLine(_ sender: Any?) {
        performDeletion { super.deleteToBeginningOfLine(sender) }
    }

    override func deleteToEndOfLine(_ sender: Any?) {
        performDeletion { super.deleteToEndOfLine(sender) }
    }

    override func deleteToBeginningOfParagraph(_ sender: Any?) {
        performDeletion { super.deleteToBeginningOfParagraph(sender) }
    }

    override func deleteToEndOfParagraph(_ sender: Any?) {
        performDeletion { super.deleteToEndOfParagraph(sender) }
    }

    private func performDeletion(_ edit: () -> Void) {
        guard isEditable else { return }
        if hasMultipleTextRanges, !hasMarkedText() {
            performDirectEdit(edit)
        } else {
            inputUndo.perform(edit)
        }
    }
}
