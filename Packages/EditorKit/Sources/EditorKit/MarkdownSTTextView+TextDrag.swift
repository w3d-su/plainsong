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

    func allowsInsertion(at offset: Int) -> Bool {
        let length = (source as NSString).length
        guard offset >= 0, offset != NSNotFound, offset <= length else { return false }
        // Both edges would put the text back where it was, leaving an empty Undo step.
        return !ranges.contains {
            $0.length > 0 && $0.location <= offset && offset <= NSMaxRange($0)
        }
    }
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
        textDragOrigin = nil
        if source === self, let storage = MarkdownTextView.textStorage(of: self) {
            let selections = textLayoutManager.textSelections
            textDragOrigin = EditorTextDragOrigin(
                selections: selections,
                ranges: selections.flatMap(\.textRanges).map { NSRange($0, in: textContentManager) },
                typingAttributes: typingAttributes,
                source: storage.string
            )
            if let item = items.first {
                EditorTextDragPicture.show(selections.flatMap(\.textRanges), in: self, on: item)
            }
        }
        return super.beginDraggingSession(with: items, event: event, source: source)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard super.prepareForDragOperation(sender) else { return false }
        guard (sender.draggingSource as AnyObject?) === self else {
            // An interrupted session may have left either snapshot behind. STTextView
            // decides whether to move local text solely from its own saved selections.
            cleanUpAfterDragOperation()
            return true
        }
        guard let textDragOrigin else { return false }
        return acceptsDrop(of: textDragOrigin)
    }

    private func acceptsDrop(of origin: EditorTextDragOrigin) -> Bool {
        // A reload during the drag moves the text away from the ranges.
        guard MarkdownTextView.plainTextMatches(self, origin.source),
              let storage = MarkdownTextView.textStorage(of: self),
              origin.ranges.allSatisfy({ $0.fits(inUTF16Length: storage.length) })
        else { return false }

        // The insertion ends an IME composition, which moves the text it was aimed at.
        guard isEditable, !hasMarkedText(),
              let dropPoint = textLayoutManager.textSelections.flatMap(\.textRanges).first,
              origin.allowsInsertion(at: NSRange(dropPoint, in: textContentManager).location)
        else {
            restoreSelection(from: origin)
            return false
        }
        // Preflight can install a different source and clamp the drop caret. Only
        // restore the original selection if its offsets still describe the same text.
        if let coordinator = textDelegate as? MarkdownTextViewCoordinator,
           !coordinator.preflightTextMutation(in: self)
        {
            if MarkdownTextView.plainTextMatches(self, origin.source) {
                restoreSelection(from: origin)
            }
            return false
        }
        return true
    }

    private func restoreSelection(from origin: EditorTextDragOrigin) {
        textLayoutManager.textSelections = origin.selections
        typingAttributes = origin.typingAttributes
        needsLayout = true
    }
}
