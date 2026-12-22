import AppKit
import STTextView

extension MarkdownSTTextView {
    /// Edit ▸ Delete, and the second half of Cut: STTextView's `cut(_:)` copies, then calls this.
    ///
    /// STTextView deletes the selected ranges from first to last at the offsets they had
    /// before the first deletion, so every later range removed the wrong text. One range has
    /// nothing after it to shift and keeps STTextView's own path.
    override func delete(_ sender: Any?) {
        let selections = allSelectedRanges
        guard selections.contains(where: { $0.length > 0 }) else { return }
        guard selections.count > 1 else {
            super.delete(sender)
            return
        }
        (textDelegate as? MarkdownTextViewCoordinator)?.deleteSelectedRanges(in: self)
    }

    /// Every selected range and caret. `selectedRange()` reports only the last one.
    var allSelectedRanges: [NSRange] {
        textLayoutManager.textSelections.flatMap(\.textRanges).map { NSRange($0, in: textContentManager) }
    }

    func selectRanges(_ ranges: [NSRange]) {
        let textRanges = ranges.compactMap { NSTextRange($0, in: textContentManager) }
        guard textRanges.count == ranges.count else { return }
        textLayoutManager.textSelections = textRanges.map {
            NSTextSelection(range: $0, affinity: .downstream, granularity: .character)
        }
        needsLayout = true
    }
}

/// Several selected ranges removed by one replacement, from the first range to the last.
struct EditorSelectionDeletion {
    let enclosing: NSRange
    /// The unselected text in between. It keeps its attributes, so highlighting and WYSIWYG
    /// folds stay in place until the next highlight pass, as after any other deletion.
    let remaining: NSAttributedString

    /// Nil when nothing is selected or a range does not fit the storage. The ranges can come
    /// in any order, touch or overlap, and carets are ignored.
    init?(selections: [NSRange], in storage: NSAttributedString) {
        let ranges = selections.filter { $0.length > 0 }.sorted { $0.location < $1.location }
        guard let first = ranges.first else { return nil }
        let enclosing = ranges.reduce(first, NSUnionRange)
        guard NSMaxRange(enclosing) <= storage.length else { return nil }

        let remaining = NSMutableAttributedString()
        var keptStart = enclosing.location
        for range in ranges {
            if range.location > keptStart {
                remaining.append(storage.attributedSubstring(from: NSRange(
                    location: keptStart,
                    length: range.location - keptStart
                )))
            }
            keptStart = max(keptStart, NSMaxRange(range))
        }
        self.enclosing = enclosing
        self.remaining = remaining
    }
}

@MainActor
extension MarkdownTextViewCoordinator {
    /// Deletes every selected range as one native edit, one publication and one Undo step,
    /// through Replace All's authorized insert, so App accepts or refuses all of them. The
    /// caret ends up where the first range was, as after the Delete key.
    ///
    /// Preflight can install App's newer source. It then refuses the command, and the ranges
    /// are read only after it succeeds. A composition is left alone: ending it here would
    /// move the text the ranges point at.
    func deleteSelectedRanges(in textView: MarkdownSTTextView) {
        guard textView.isEditable, !textView.hasMarkedText(), !editingBehaviorGuard.isApplying else { return }
        performPreflightedTextMutation(in: textView) {
            let selections = textView.allSelectedRanges
            guard let storage = MarkdownTextView.textStorage(of: textView),
                  let deletion = EditorSelectionDeletion(selections: selections, in: storage)
            else { return }
            let caret = NSRange(location: deletion.enclosing.location, length: 0)
            guard let base = currentInstalledSourceSnapshot else {
                // Without an App source contract nothing can refuse the edit.
                EditingBehaviorsSupport.applyReplacement(
                    deletion.remaining.string,
                    replacementRange: deletion.enclosing,
                    newSelection: caret,
                    to: textView,
                    editingGuard: editingBehaviorGuard
                )
                return
            }
            insertAuthorizedBatch(
                deletion.remaining,
                enclosing: deletion.enclosing,
                postSelection: caret,
                preWriteSource: base.source,
                preWriteRevision: base.revision,
                in: textView
            )
            // App refused the edit and the text is back, so select the same ranges again.
            if currentInstalledSourceSnapshot == base {
                textView.selectRanges(selections)
            }
        }
    }
}
