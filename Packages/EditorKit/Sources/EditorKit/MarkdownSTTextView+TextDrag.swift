import AppKit
import MarkdownCore
import STTextView

/// What the editor had selected when a drag of that text began.
struct EditorTextDragOrigin {
    let selections: [NSTextSelection]
    let ranges: [NSRange]
    let typingAttributes: [NSAttributedString.Key: Any]
    /// The text the ranges belong to.
    let source: String
}

/// Drags of selected text that start in this editor.
///
/// At the drop, STTextView deletes the ranges it recorded when the drag began, then inserts
/// the text at the drop point, moved back only by the ranges that end before it. For a drop
/// inside a dragged range that offset is wrong, so the text was lost or landed inside the next
/// word. The recorded ranges are wrong too once the text has changed. AppKit asks
/// `prepareForDragOperation` whether a view takes the drop, so those drops are refused there
/// and every other one stays STTextView's own.
extension MarkdownSTTextView {
    override func beginDraggingSession(
        with items: [NSDraggingItem],
        event: NSEvent,
        source: any NSDraggingSource
    ) -> NSDraggingSession {
        // STTextView keeps its own copy of the ranges, but not where a subclass can read it.
        if source === self {
            let selections = textLayoutManager.textSelections
            textDragOrigin = EditorTextDragOrigin(
                selections: selections,
                ranges: selections.flatMap(\.textRanges).map { NSRange($0, in: textContentManager) },
                typingAttributes: typingAttributes,
                source: MarkdownTextView.textStorage(of: self)?.string ?? ""
            )
        }
        return super.beginDraggingSession(with: items, event: event, source: source)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard super.prepareForDragOperation(sender) else { return false }
        guard let textDragOrigin else { return true }
        return acceptsDrop(of: textDragOrigin)
    }

    private func acceptsDrop(of origin: EditorTextDragOrigin) -> Bool {
        // A reload during the drag moves the text away from the ranges.
        guard ExactSourceText.matches(MarkdownTextView.textStorage(of: self)?.string ?? "", origin.source),
              let dropPoint = textLayoutManager.textSelections.flatMap(\.textRanges).first
        else { return false }
        let offset = NSRange(dropPoint, in: textContentManager).location
        // At either end the text would go back where it was, leaving an Undo step for nothing.
        let isOnDraggedText = origin.ranges.contains {
            $0.length > 0 && $0.location <= offset && offset <= NSMaxRange($0)
        }
        // The insertion ends an IME composition, which moves the text it was aimed at.
        guard !isOnDraggedText, !hasMarkedText() else {
            // During the drag the drop point replaced the selection.
            textLayoutManager.textSelections = origin.selections
            typingAttributes = origin.typingAttributes
            needsLayout = true
            return false
        }
        // If App holds a newer source, this installs it and refuses the drop. The deletion
        // would do the same, but the insertion would still follow, at an offset in the old text.
        return (textDelegate as? MarkdownTextViewCoordinator)?.preflightTextMutation(in: self) ?? true
    }
}
