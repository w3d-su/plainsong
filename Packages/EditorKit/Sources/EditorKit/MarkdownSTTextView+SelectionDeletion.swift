import AppKit
import MarkdownCore
import STTextView

extension MarkdownSTTextView {
    /// STTextView 2.4.1 exposes both validation methods as public, non-open Swift methods.
    /// Add the AppKit overrides only to this subclass, leaving STTextView itself untouched.
    static let selectionMenuValidation: Void = {
        let overrides = [
            (#selector(NSMenuItemValidation.validateMenuItem(_:)), #selector(validateSelectionMenuItem(_:))),
            (#selector(NSUserInterfaceValidations.validateUserInterfaceItem(_:)), #selector(validateSelectionItem(_:))),
        ]
        for (selector, implementation) in overrides {
            guard let method = class_getInstanceMethod(MarkdownSTTextView.self, implementation),
                  class_addMethod(
                      MarkdownSTTextView.self,
                      selector,
                      method_getImplementation(method),
                      method_getTypeEncoding(method)
                  )
            else {
                assertionFailure("Cannot install editor validation for \(selector)")
                continue
            }
        }
    }()

    @objc private func validateSelectionMenuItem(_ item: NSMenuItem) -> Bool {
        validateSelectionAction(item.action) ?? super.validateMenuItem(item)
    }

    @objc private func validateSelectionItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        validateSelectionAction(item.action) ?? super.validateUserInterfaceItem(item)
    }

    private func validateSelectionAction(_ action: Selector?) -> Bool? {
        switch action {
        case #selector(cut(_:)), #selector(delete(_:)):
            guard isEditable, !hasMarkedText() else { return false }
        case #selector(copy(_:)):
            guard isSelectable else { return false }
        case Selector(("undo:")), Selector(("redo:")):
            // STTextView keeps the marked range where it was, so the next key would edit other text.
            return hasMarkedText() ? false : nil
        default:
            return nil
        }
        return !textLayoutManager.documentRange.isEmpty && textLayoutManager.textSelections.contains {
            $0.textRanges.contains { !$0.isEmpty }
        }
    }

    /// Edit ▸ Delete, and the second half of Cut: STTextView's `cut(_:)` copies, then calls this.
    ///
    /// STTextView deletes the selected ranges from first to last at the offsets they had
    /// before the first deletion, so every later range removed the wrong text. One range has
    /// nothing after it to shift and keeps STTextView's own path.
    override func delete(_ sender: Any?) {
        let selections = allSelectedRanges
        guard isEditable, !hasMarkedText(), selections.contains(where: { $0.length > 0 }) else { return }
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
    let priorSelection: NSRange
    /// The unselected text in between. It keeps its attributes, so highlighting and WYSIWYG
    /// folds stay in place until the next highlight pass, as after any other deletion.
    let remaining: NSAttributedString

    /// Nil when nothing is selected or a range does not fit the storage. The ranges can come
    /// in any order, touch or overlap, and carets are ignored.
    init?(selections: [NSRange], in storage: NSAttributedString) {
        guard selections.allSatisfy({ $0.fits(inUTF16Length: storage.length) }),
              let priorSelection = selections.last(where: { $0.length > 0 })
        else { return nil }
        self.priorSelection = priorSelection
        let ranges = selections.filter { $0.length > 0 }.sorted { $0.location < $1.location }
        let enclosing = ranges.reduce(priorSelection, NSUnionRange)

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
            let original = textView.textLayoutManager.textSelections
            let selections = textView.allSelectedRanges
            guard let storage = MarkdownTextView.textStorage(of: textView),
                  let deletion = EditorSelectionDeletion(selections: selections, in: storage)
            else { return }
            let caret = NSRange(location: deletion.enclosing.location, length: 0)
            guard let base = currentInstalledSourceSnapshot else {
                applyStandaloneDeletion(deletion, caret: caret, storage: storage, in: textView)
                return
            }
            insertAuthorizedBatch(
                .attributed(deletion.remaining),
                priorSelection: deletion.priorSelection,
                enclosing: deletion.enclosing,
                postSelection: caret,
                preWrite: base,
                in: textView
            )
            // App refused the edit and the text is back, so select the same ranges again.
            if currentInstalledSourceSnapshot == base {
                // Rebuild locations in the restored storage, retaining column groups and affinity.
                let ranges = selections.compactMap { NSTextRange($0, in: textView.textContentManager) }
                guard ranges.count == selections.count else { return }
                var remaining = ranges[...]
                textView.textLayoutManager.textSelections = original.map { selection in
                    let count = selection.textRanges.count
                    defer { remaining = remaining.dropFirst(count) }
                    return selection.textSelection(Array(remaining.prefix(count)))
                }
                textView.needsLayout = true
            }
        }
    }

    private func applyStandaloneDeletion(
        _ deletion: EditorSelectionDeletion,
        caret: NSRange,
        storage: NSTextStorage,
        in textView: MarkdownSTTextView
    ) {
        // Plugins can veto the insert after the coordinator authorizes it. Open the
        // group only after storage shrinks, just before STTextView registers native Undo.
        let expectedLength = storage.length - deletion.enclosing.length + deletion.remaining.length
        let wasEditing = isUserEditing
        let manager = textView.undoManager
        var applied = false
        let observer = NotificationCenter.default.addObserver(
            forName: STTextView.textDidChangeNotification, object: textView, queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                guard !applied, MarkdownTextView.textStorage(of: textView)?.length == expectedLength else { return }
                applied = true
                manager?.beginUndoGrouping()
            }
        }
        textView.breakUndoCoalescing()
        editingBehaviorGuard.isApplying = true
        defer {
            NotificationCenter.default.removeObserver(observer)
            editingBehaviorGuard.isApplying = false
            if applied { manager?.endUndoGrouping() }
            textView.breakUndoCoalescing()
        }
        textView.insertText(deletion.remaining, replacementRange: deletion.enclosing)
        guard applied else {
            isUserEditing = wasEditing
            return
        }
        textView.textSelection = caret
        guard manager != nil else { return }
        EditorReplaceBatchSelectionUndo(textView: textView).register(
            priorSelection: deletion.priorSelection,
            postSelection: caret
        )
    }
}
