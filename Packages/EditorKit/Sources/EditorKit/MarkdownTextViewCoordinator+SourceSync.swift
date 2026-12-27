import AppKit
import MarkdownCore
import STTextView

extension MarkdownTextViewCoordinator {
    /// STTextView's non-open setMarkedText can still receive an in-flight IME
    /// callback after input is disabled. Unmarking removes the provisional text,
    /// but an explicit replacement may also have removed part of the source.
    func cancelReadOnlyComposition(in view: MarkdownSTTextView, discarding context: NSTextInputContext? = nil) {
        guard !isUpdating, !view.isEditable, view.hasMarkedText() else { return }
        let base = currentInstalledSourceSnapshot?.source ?? text
        let caret = view.markedRange().location
        isUpdating = true
        // The input method may synchronously unmark. Keep its callbacks inside
        // the restoration and preserve the original source and caret above.
        context?.discardMarkedText()
        if view.hasMarkedText() { view.unmarkText() }
        isUpdating = false
        view.clearPotentialMarkedTextReplacementRangeIfUnmarked()
        // Unmarking under isUpdating skips the normal post-composition cleanup.
        view.flushDeferredImageMarkerRemoval()
        let restoredByUnmarking = nativeTextMatches(view, base)
        if !restoredByUnmarking {
            applyReconciledSource(base, replacing: "", preservingHistory: true, in: view)
        }
        isNativeSourceSynchronized = true
        isUserEditing = false
        isUpdating = true
        view.textSelection = NSRange(location: min(caret, base.utf16.count), length: 0)
        isUpdating = false
        publishAppliedSelection(view.selectedRange())
        // Only a composition that began while editable invalidated the thumbnail
        // plan and could have left a request waiting for marked text to clear.
        if isSourceSynchronizationPending {
            if restoredByUnmarking {
                imageThumbnailPresentationController.documentTextDidChange(in: view)
                if lastAppliedHighlightFoldPlan?.imageRegions.isEmpty == false {
                    requestReconciledSourcePresentation()
                }
            }
            schedulePendingNavigationAfterInput(in: view)
        }
        settleSourceSynchronizationPending()
        scheduleDeferredDocumentTransitionRetry()
    }

    func scheduleMarkedTextReplacementRangeCleanup(
        for textView: MarkdownSTTextView
    ) {
        Task { @MainActor [weak textView] in
            await Task.yield()
            textView?.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            textView?.flushDeferredImageMarkerRemoval()
        }
    }

    /// A captured pre-restore representable value may arrive even after the fresh
    /// parse applied. Keep this floor until the next reconciliation, so it stays raw.
    func canApplyHighlightRevision(_ revision: Int) -> Bool {
        !hasDeferredReconciliationPresentation
            && (minimumReconciledHighlightRevision.map { revision >= $0 } ?? true)
    }

    func applyReconciledSource(
        _ source: String,
        replacing _: String,
        preservingHistory: Bool = false,
        in textView: STTextView
    ) {
        let selection = textView.selectedRange()
        if !preservingHistory {
            discardSourceHistory(in: textView)
        }
        let clampedSelection = assignWholeSource(source, to: textView)
        if clampedSelection != selection {
            // Writer preflight can refuse the native edit, leaving no later selection
            // notification to update the binding used by WYSIWYG parsing.
            publishAppliedSelection(clampedSelection)
        }

        requestReconciledSourcePresentation()
    }

    /// A reused editor's undo ranges belong to the old source, even after a new
    /// native edit puts a valid action on top of them.
    func discardSourceHistory(in textView: STTextView) {
        sourceHistoryObserver = nil
        lastNativeEdit = nil
        textView.breakUndoCoalescing()
        guard let history = textView.undoManager else { return }
        // removeAllActions() also resets the caller's registration suspension.
        // An edit made with registration off cannot add a late native action.
        guard history.isUndoRegistrationEnabled else {
            history.removeAllActions(withTarget: textView)
            return
        }
        let completion: Notification.Name
        if history.isUndoing || history.isRedoing {
            // Stop remaining keystrokes in the current coalesced action before
            // they can run against the replacement text. Leave its group open.
            history.removeAllActions(withTarget: textView)
            completion = history.isUndoing ? .NSUndoManagerDidUndoChange : .NSUndoManagerDidRedoChange
        } else {
            if history.groupingLevel == 0 {
                history.removeAllActions()
                guard isChangingNativeText else { return }
            }
            completion = .NSUndoManagerDidCloseUndoGroup
        }

        // STTextView registers the triggering edit *after* its delegate returns.
        // Clear that group too, once the outermost group (or Undo/Redo) finishes.
        // Removing actions while a group is open would unbalance its caller.
        sourceHistoryObserver = CoordinatorNotificationObserver(NotificationCenter.default.addObserver(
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
                } else {
                    history.removeAllActions(withTarget: textView)
                }
            }
        })
    }

    /// The single whole-source assignment. `textView.text =` erases every storage
    /// attribute — highlighting, WYSIWYG folds, link folding, image markers and Find
    /// decoration — so every call site routes through here: `isUpdating` covers the
    /// write, the previous selection is restored clamped to the new length, and the
    /// presentation bookkeeping whose attributes are now gone is discarded. The image
    /// reset is mandatory: `WYSIWYGImagePresentationController.documentTextDidChange`
    /// samples only UTF-16 length plus the first and last 64 units, so a same-length
    /// replacement with identical ends would otherwise keep markers the assignment
    /// erased. Returns the clamped selection for callers that must publish it.
    /// This never requests a parse; each site knows whether its change already
    /// schedules one.
    @discardableResult
    func assignWholeSource(_ source: String, to textView: STTextView) -> NSRange {
        cancelCompletionRequest(in: textView)
        let selection = textView.selectedRange()
        isUpdating = true
        textView.text = source
        let clampedSelection = selection.clamped(toLength: (source as NSString).length)
        textView.textSelection = clampedSelection
        isUpdating = false
        discardPresentationBookkeepingAfterWholeSourceAssignment(in: textView)
        return clampedSelection
    }

    /// Whole-source assignment removes every presentation attribute. Retain the applied
    /// revision so an older styledText value cannot be reused, but discard plans, Find
    /// decoration caches and asynchronous image work that belong to the cleared
    /// presentation. Image ownership must be reset explicitly: its recorded-source check
    /// is a length-plus-endpoints sample, so same-length text with the same ends would
    /// otherwise keep markers the assignment erased. Call after the assignment, so the
    /// controller records the new storage text. This never requests a parse itself.
    func discardPresentationBookkeepingAfterWholeSourceAssignment(in textView: STTextView) {
        lastAppliedHighlightFoldPlan = nil
        appliedFindMatchHighlight = nil
        appliedFindMatchHighlightSpan = nil
        appliedFindMatchHighlightMaterialisation = nil
        if let textView = textView as? MarkdownSTTextView {
            textView.replacePresentationSnapshot = nil
            imageThumbnailPresentationController.presentationWasReset(in: textView)
        }
    }

    /// App's Reload / Keep Mine synchronizer for this exact installation.
    ///
    /// Keep Mine delivers the *unchanged* session snapshot. Whole-source assignment would
    /// erase every presentation attribute (highlighting, WYSIWYG folds, link folding, image
    /// markers, Find decoration) while the App text never changed, so no reparse would be
    /// scheduled and the editor would stay raw until the next keystroke. When the native
    /// source already equals the snapshot exactly (UTF-16, no normalization) there is
    /// nothing to install: the snapshot is only accepted, and selection, undo and every
    /// attribute stay untouched. A snapshot with different text (Reload) still assigns and
    /// then discards the same presentation bookkeeping as `applyReconciledSource` (fold
    /// plan, presentation snapshot, Find caches, image ownership) without requesting a
    /// parse: the App text change already schedules the ordinary one. The image reset is
    /// required even then, because a same-length Reload with the same endpoints would
    /// otherwise look like the recorded source and never rebuild its erased markers.
    /// The comparison runs only while an external-change resolution converges, never on
    /// the typing path. Marked text and a pending writer lease still defer unchanged.
    func synchronizeInstalledSource(
        _ snapshot: EditorDocumentSourceSnapshot,
        in textView: STTextView
    ) -> Bool {
        guard !hasPendingWriterLease,
              !textView.hasMarkedText()
        else {
            return false
        }

        if !nativeTextMatches(textView, snapshot.source) {
            discardSourceHistory(in: textView)
            assignWholeSource(snapshot.source, to: textView)
        }
        installedDocument.acceptSourceSnapshot(snapshot)
        isNativeSourceSynchronized = true
        isUserEditing = false
        return true
    }

    func invalidateDeferredReconciledSourcePresentation() {
        reconciledSourcePresentationGeneration &+= 1
        hasDeferredReconciliationPresentation = false
        // Keep the numeric floor across document switches: a captured old view
        // can still carry pre-restore styling whose source matches the new document.
    }

    private func requestReconciledSourcePresentation() {
        reconciledSourcePresentationGeneration &+= 1
        hasDeferredReconciliationPresentation = false
        guard invalidateReconciledPresentation != nil else {
            minimumReconciledHighlightRevision = nil
            return
        }
        guard isInsideRepresentableUpdate else {
            minimumReconciledHighlightRevision = invalidateReconciledPresentation?()
            return
        }

        // Block every produced result until the callback can safely write SwiftUI
        // state. Selection publication was enqueued first, so parsing sees its clamp.
        hasDeferredReconciliationPresentation = true
        let generation = reconciledSourcePresentationGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, reconciledSourcePresentationGeneration == generation else { return }
            hasDeferredReconciliationPresentation = false
            minimumReconciledHighlightRevision = invalidateReconciledPresentation?()
        }
    }

    @discardableResult
    func syncTextFromTextViewIfNeeded(_ textView: STTextView) -> Bool {
        guard multiRangeUndo == nil else { return false }
        if !textView.isEditable, textView.hasMarkedText() { return false }
        if shouldDeferTextSync(from: textView) {
            isNativeSourceSynchronized = false
            beginSourceSynchronizationPending()
            return false
        }
        if installedDocument.hasSourceContract,
           isNativeSourceSynchronized,
           !isSourceSynchronizationPending
        {
            return false
        }

        switch publishNativeSource(in: textView) {
        case .accepted, .replaced: return true
        case .unchanged: return false
        case let .rejected(restored, _): return restored
        }
    }

    enum NativePublication {
        case accepted
        case replaced
        case unchanged
        case rejected(restored: Bool, preservesHistory: Bool)
    }

    func publishNativeSource(in textView: STTextView) -> NativePublication {
        // SwiftUI compares published strings frequently. Prefer native UTF-8 and
        // preserve the bridged storage string if a surrogate is unpaired.
        let storage = MarkdownTextView.textStorage(of: textView)
        let newText = storage.flatMap { nativeSourceCache.copy(from: $0) }
            ?? storage?.string ?? textView.text ?? ""
        if !installedDocument.hasSourceContract,
           nativeSourceStringMatches(newText, text)
        {
            installedDocument.refreshSourceSnapshot()
            isNativeSourceSynchronized = true
            settleSourceSynchronizationPending()
            return .unchanged
        }
        guard let publicationResult = installedDocument.publishSource(
            newText,
            installationID: documentBindingInstallationID
        ) else {
            text = newText
            isNativeSourceSynchronized = true
            settleSourceSynchronizationPending()
            return .accepted
        }

        return applySourcePublication(publicationResult, nativeText: newText, in: textView)
    }

    private func applySourcePublication(
        _ publicationResult: EditorDocumentSourcePublicationResult,
        nativeText: String,
        in textView: STTextView
    ) -> NativePublication {
        switch publicationResult {
        case let .accepted(snapshot, sourceWasReconciled):
            if let binding = installedDocument.installedBindingID, !sourceWasReconciled {
                lastNativeEdit = (binding, snapshot.revision)
            } else {
                lastNativeEdit = nil
            }
            let replaced = sourceWasReconciled && !nativeSourceStringMatches(nativeText, snapshot.source)
            if replaced {
                applyReconciledSource(snapshot.source, replacing: nativeText, in: textView)
            }
            installedDocument.acceptSourceSnapshot(snapshot)
            isNativeSourceSynchronized = true
            settleSourceSynchronizationPending()
            return replaced ? .replaced : .accepted
        case let .rejected(snapshot):
            sourceRejectionGeneration &+= 1
            lastNativeEdit = nil
            let preservesHistory = preserveHistoryForRollback(to: snapshot, in: textView)
            // Equal text skips whole-source assignment but still ends the rejected edit.
            cancelCompletionRequest(in: textView)
            let didRestoreSource = !nativeTextMatches(
                textView,
                snapshot.source
            )
            if didRestoreSource {
                applyReconciledSource(
                    snapshot.source, replacing: nativeText,
                    preservingHistory: preservesHistory, in: textView
                )
            } else if isChangingNativeText, !preservesHistory {
                discardSourceHistory(in: textView)
            }
            installedDocument.synchronizeSourceSnapshot(snapshot)
            isNativeSourceSynchronized = true
            settleSourceSynchronizationPending()
            installedDocument.releaseWriter(
                installationID: documentBindingInstallationID
            )
            scheduleDeferredDocumentTransitionRetry()
            return .rejected(restored: didRestoreSource, preservesHistory: preservesHistory)
        }
    }

    private func preserveHistoryForRollback(
        to snapshot: EditorDocumentSourceSnapshot,
        in textView: STTextView
    ) -> Bool {
        guard snapshot == currentInstalledSourceSnapshot else { return false }
        // Replace and Replace All have their own registration guard. Undo and
        // Redo already popped an action and must discard the rest of that group.
        if guardedReplacementBase == snapshot || !isChangingNativeText { return true }
        guard let view = textView as? MarkdownSTTextView else { return false }
        return view.inputUndo.suppressRejectedInput(in: view)
    }

    private func shouldDeferTextSync(from textView: STTextView) -> Bool {
        if let textView = textView as? MarkdownSTTextView,
           textView.isSuppressingIntermediateMarkedTextRemoval
        {
            return true
        }

        return textView.hasMarkedText()
    }
}
