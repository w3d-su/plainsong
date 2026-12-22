import AppKit
import STTextView

/// STTextView commands that read the selection, then replace each range without calling
/// shouldChangeText. They must catch up with App first, or the later ranges would be
/// written at their old offsets in the source that the first refusal installed.
extension MarkdownSTTextView {
    /// Paste, text drops and Services arrive here. A refusal keeps the earlier history.
    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        var didRead = false
        performDirectEdit { didRead = super.readSelection(from: pboard, type: type) }
        return didRead
    }

    override func yank(_ sender: Any?) {
        performDirectEdit { super.yank(sender) }
    }

    override func capitalizeWord(_ sender: Any?) {
        guard isEditable else { return }
        performDirectEdit { super.capitalizeWord(sender) }
    }

    override func lowercaseWord(_ sender: Any?) {
        guard isEditable else { return }
        performDirectEdit { super.lowercaseWord(sender) }
    }

    override func uppercaseWord(_ sender: Any?) {
        guard isEditable else { return }
        performDirectEdit { super.uppercaseWord(sender) }
    }

    private func performDirectEdit(_ edit: () -> Void) {
        guard directEditPreflight?(self) != false else { return }
        inputUndo.perform(edit)
    }
}
