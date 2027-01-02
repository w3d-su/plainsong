import AppKit
import MarkdownCore
import STTextView

/// Replacing the installed source: its undo history, its presentation and the whole-source assignment.
@MainActor
extension MarkdownTextViewCoordinator {
    /// A reused editor's undo ranges belong to the old source, even after a new native edit
    /// puts a valid action on top of them.
    func discardSourceHistory(in textView: STTextView) {
        sourceHistoryObserver = nil
        lastNativeEdit = nil
        textView.breakUndoCoalescing()
        guard let history = textView.undoManager else { return }
        // removeAllActions() also resets the caller's registration suspension. An edit made
        // with registration off cannot add a late native action.
        guard history.isUndoRegistrationEnabled else {
            history.removeAllActions(withTarget: textView)
            return
        }
        let completion: Notification.Name
        if history.isUndoing || history.isRedoing {
            // Stop remaining keystrokes in the current coalesced action before they can run
            // against the replacement text. Leave its group open.
            history.removeAllActions(withTarget: textView)
            completion = history.isUndoing ? .NSUndoManagerDidUndoChange : .NSUndoManagerDidRedoChange
        } else {
            if history.groupingLevel == 0 {
                history.removeAllActions()
                guard isChangingNativeText else { return }
            }
            completion = .NSUndoManagerDidCloseUndoGroup
        }
        // STTextView registers the triggering edit *after* its delegate returns. Clear that group
        // too, once the outermost group (or Undo/Redo) finishes: removing actions while a group is
        // open would unbalance its caller.
        sourceHistoryObserver = NotificationToken(NotificationCenter.default.addObserver(
            forName: completion, object: history, queue: nil
        ) { [weak self, weak textView, weak history] _ in
            MainActor.assumeIsolated {
                guard let self, let textView, let history else { return }
                guard history.groupingLevel == 0 else {
                    textView.breakUndoCoalescing()
                    return
                }
                self.sourceHistoryObserver = nil
                if history.isUndoRegistrationEnabled {
                    history.removeAllActions()
                } else { history.removeAllActions(withTarget: textView) }
            }
        })
    }

    func applyReconciledSource(
        _ source: String, replacing _: String, preservingHistory: Bool = false, in textView: STTextView
    ) {
        let cur = textView.selectedRange()
        if !preservingHistory { discardSourceHistory(in: textView) }
        let clamped = assignWholeSource(source, to: textView)
        if clamped != cur { publishAppliedSelection(clamped) }
        requestReconciledSourcePresentation(in: textView)
    }

    func requestReconciledSourcePresentation(in textView: STTextView) {
        reconciledSourcePresentationGeneration &+= 1
        hasDeferredReconciliationPresentation = false
        let trigger: (() -> Int?)? = invalidateReconciledPresentation.map { fn in { fn() } }
            ?? (highlightConfiguration != nil ? (textView as? MarkdownSTTextView).map { tv in
                { [weak self, weak tv] in self.flatMap { coord in
                    tv.flatMap { coord.scheduleDirectHighlight(in: $0) }
                } }
            } : nil)
        guard let trigger else {
            minimumReconciledHighlightRevision = nil
            return
        }
        guard representableUpdateDepth > 0 else {
            minimumReconciledHighlightRevision = trigger()
            return
        }
        // Block every produced result until the callback can safely write SwiftUI
        // state. Selection publication was enqueued first, so parsing sees its clamp.
        hasDeferredReconciliationPresentation = true
        let gen = reconciledSourcePresentationGeneration
        Task { @MainActor [weak self] in
            guard let self, reconciledSourcePresentationGeneration == gen else { return }
            hasDeferredReconciliationPresentation = false
            minimumReconciledHighlightRevision = trigger()
        }
    }

    /// The single whole-source assignment. `textView.text =` erases every storage
    /// attribute — highlighting, WYSIWYG folds, link folding, image markers and Find
    /// decoration — so every call site routes through here: `isUpdating` covers the
    /// write, the previous selection is restored clamped to the new length, and the
    /// presentation bookkeeping whose attributes are now gone is discarded. The image
    /// reset is mandatory, because the assignment erased its markers. Find decoration
    /// for the same document is applied again. Returns the clamped selection for
    /// callers that must publish it.
    /// This never requests a parse; each site knows whether its change already
    /// schedules one.
    @discardableResult
    func assignWholeSource(_ source: String, to textView: STTextView) -> NSRange {
        cancelCompletionRequest(in: textView)
        let cur = textView.selectedRange()
        let preservedFind = appliedFindHighlightDocument == currentDocumentIdentity ? appliedFindMatchHighlight : nil
        isUpdating = true
        textView.text = source
        let clamped = cur.clamped(toLength: (source as NSString).length)
        textView.textSelection = clamped
        isUpdating = false
        textElementCacheTrimmer.reset()
        lastAppliedHighlightFoldPlan = nil
        appliedFindMatchHighlight = nil
        appliedFindMatchHighlightSpan = nil
        appliedFindMatchHighlightMaterialisation = nil
        if let tv = textView as? MarkdownSTTextView {
            tv.replacePresentationSnapshot = nil
            imageThumbnailPresentationController.documentTextDidChange(in: tv)
        }
        if let preservedFind, let storage = MarkdownTextView.textStorage(of: textView) {
            let vis = lastVisibleTextRange, hl = EditorFindMatchHighlight.self
            appliedFindMatchHighlightSpan = hl.apply(
                preservedFind, visibleRange: vis, previouslyDecorated: nil, to: storage
            )
            appliedFindMatchHighlightMaterialisation = hl.materialisationRange(for: vis, storageLength: storage.length)
            appliedFindMatchHighlight = preservedFind
        }
        return clamped
    }
}
