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
        let before = coordinator.sourceRejectionGeneration
        let authorized = coordinator.performPreflightedTextMutation(in: self) {
            let selection = selectedRange()
            let base = coordinator.currentInstalledSourceSnapshot
            inputUndo.perform(edit)
            if before != coordinator.sourceRejectionGeneration,
               selection.location != NSNotFound,
               base == coordinator.currentInstalledSourceSnapshot
            {
                textSelection = selection
            }
        }
        return authorized && before == coordinator.sourceRejectionGeneration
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

    override func deleteBackwardByDecomposingPreviousCharacter(_: Any?) {
        // TextKit's deletionRanges(allowsDecomposition: true) can pass a nil
        // location to NSTextContentStorage, even on an ASCII insertion point.
        // Match NSTextView by removing the last scalar of the decomposed cluster.
        performDirectEdit {
            guard let source = MarkdownTextView.textStorage(of: self)?.mutableString else { return }
            let selections = textLayoutManager.textSelections.flatMap(\.textRanges).map {
                NSRange($0, in: textContentManager)
            }
            var changes: [(range: NSTextRange, replacement: String)] = []
            var boundary = source.length
            for var range in selections.sorted(by: { $0.location > $1.location }) {
                guard range.location <= boundary else { return }
                var replacement = ""
                if range.length == 0 {
                    guard range.location > 0 else { continue }
                    let caret = range.location
                    // NSString treats the two units of CRLF as separate sequences.
                    if caret >= 2, source.character(at: caret - 1) == 10, source.character(at: caret - 2) == 13 {
                        range = NSRange(location: caret - 2, length: 2)
                    } else {
                        range = source.rangeOfComposedCharacterSequence(at: caret - 1)
                        guard NSMaxRange(range) == caret else { return }
                        let cluster = source.substring(with: range)
                        replacement = String(cluster.decomposedStringWithCanonicalMapping.unicodeScalars.dropLast())
                    }
                }
                guard NSMaxRange(range) <= boundary, let target = NSTextRange(range, in: textContentManager) else {
                    return
                }
                changes.append((target, replacement))
                boundary = range.location
            }
            applyDecomposingDeletions(changes, selections: selections)
        }
    }

    private func applyDecomposingDeletions(
        _ changes: [(range: NSTextRange, replacement: String)], selections: [NSRange]
    ) {
        guard !changes.isEmpty else { return }
        // Each native replacement leaves just its own caret. Compute the
        // final positions from the original UTF-16 ranges before editing.
        var carets = IndexSet()
        if selections.count > 1 {
            if selections.contains(NSRange(location: 0, length: 0)) { carets.insert(0) }
            var shift = 0
            for change in changes.reversed() {
                let range = NSRange(change.range, in: textContentManager)
                shift += change.replacement.utf16.count - range.length
                carets.insert(NSMaxRange(range) + shift)
            }
        }
        for (range, replacement) in changes {
            replaceCharacters(in: range, with: replacement)
        }
        guard !carets.isEmpty else { return }
        let start = textContentManager.documentRange.location
        textLayoutManager.textSelections = carets.compactMap { offset in
            guard let location = textContentManager.location(start, offsetBy: offset) else { return nil }
            return NSTextSelection(location, affinity: .downstream)
        }
        needsLayout = true
        needsDisplay = true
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
