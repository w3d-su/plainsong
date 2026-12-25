import AppKit
import MarkdownCore
import STTextView

// MARK: - Source Sync, Writer Activation & Text Delegate

@MainActor
extension MarkdownTextViewCoordinator {
    @discardableResult
    func syncTextFromTextViewIfNeeded(_ textView: STTextView) -> Bool {
        if shouldDeferTextSync(from: textView) {
            isNativeSourceSynchronized = false
            beginSourceSynchronizationPending()
            return false
        }
        if installedDocument.hasSourceContract, isNativeSourceSynchronized, !isSourceSynchronizationPending {
            return false
        }
        let storage = MarkdownTextView.textStorage(of: textView)
        if !installedDocument.hasSourceContract,
           let storage,
           ExactSourceText.matches(storage: storage.mutableString, source: text)
        {
            installedDocument.recordFullSourceComparison(.nativeView)
            installedDocument.refreshSourceSnapshot()
            isNativeSourceSynchronized = true
            settleSourceSynchronizationPending()
            return false
        }
        let newText = storage.flatMap { ExactSourceText.nativeCopy(of: $0.mutableString) }
            ?? storage?.string ?? textView.text ?? ""
        guard let publicationResult = installedDocument.publishSource(
            newText, installationID: documentBindingInstallationID
        ) else {
            text = newText
            isNativeSourceSynchronized = true
            settleSourceSynchronizationPending()
            return true
        }
        return applySourcePublication(publicationResult, nativeText: newText, in: textView)
    }

    private func applySourcePublication(
        _ publicationResult: EditorDocumentSourcePublicationResult,
        nativeText: String,
        in textView: STTextView
    ) -> Bool {
        switch publicationResult {
        case let .accepted(snapshot, sourceWasReconciled):
            if sourceWasReconciled, !nativeSourceStringMatches(nativeText, snapshot.source) {
                applyReconciledSource(snapshot.source, replacing: nativeText, in: textView)
            }
            installedDocument.acceptSourceSnapshot(snapshot)
            isNativeSourceSynchronized = true
            settleSourceSynchronizationPending()
            return true
        case let .rejected(snapshot):
            let didRestore = !nativeTextMatches(textView, snapshot.source)
            if didRestore { applyReconciledSource(snapshot.source, replacing: nativeText, in: textView) }
            installedDocument.synchronizeSourceSnapshot(snapshot)
            isNativeSourceSynchronized = true
            settleSourceSynchronizationPending()
            installedDocument.releaseWriter(installationID: documentBindingInstallationID)
            scheduleDeferredDocumentTransitionRetry()
            return didRestore
        }
    }

    private func shouldDeferTextSync(from textView: STTextView) -> Bool {
        (textView as? MarkdownSTTextView)?.isSuppressingMarkedTextRemoval == true || textView.hasMarkedText()
    }

    @discardableResult
    func performPreflightedTextMutation(in textView: STTextView, _ mutation: () -> Void) -> Bool {
        guard !isUpdating, preflightTextMutation(in: textView) else { return false }
        withWriterAuthorizedTextMutation(in: textView, mutation)
        return true
    }

    func applyPreflightedEditingBehavior(_ proposal: EditingBehaviorProposal, to textView: STTextView) -> Bool {
        guard case .textMutation = proposal else {
            return EditingBehaviorsSupport.apply(proposal, to: textView, editingGuard: editingBehaviorGuard)
        }
        return withWriterAuthorizedTextMutation(in: textView) {
            EditingBehaviorsSupport.apply(proposal, to: textView, editingGuard: editingBehaviorGuard)
        }
    }

    func preflightTextMutation(in textView: STTextView, allowsPendingStalePublication: Bool = false) -> Bool {
        if allowsPendingStalePublication, isSourceSynchronizationPending, !installedDocument.isSourceRevisionCurrent() {
            return true
        }
        return requestWriterActivation(in: textView)
    }

    func beginAsynchronousTextMutationLease(in textView: STTextView) -> Bool {
        guard !isUpdating, !isSourceSynchronizationPending, preflightTextMutation(in: textView) else { return false }
        let wasPending = hasPendingWriterLease
        asynchronousTextMutationLeaseCount += 1
        if !wasPending {
            installedDocument.reportPendingSource(
                EditorDocumentPendingSourceEvent.began, installationID: documentBindingInstallationID
            )
        }
        return true
    }

    func endAsynchronousTextMutationLease() {
        guard asynchronousTextMutationLeaseCount > 0 else { return }
        asynchronousTextMutationLeaseCount -= 1
        guard !hasPendingWriterLease else { return }
        installedDocument.reportPendingSource(
            EditorDocumentPendingSourceEvent.synchronized, installationID: documentBindingInstallationID
        )
        scheduleDeferredDocumentTransitionRetry()
    }

    func beginSourceSynchronizationPending() {
        guard !isSourceSynchronizationPending else { return }
        let wasPending = hasPendingWriterLease
        isSourceSynchronizationPending = true
        if !wasPending {
            installedDocument.reportPendingSource(
                EditorDocumentPendingSourceEvent.began, installationID: documentBindingInstallationID
            )
        }
    }

    func settleSourceSynchronizationPending() {
        guard isSourceSynchronizationPending else { return }
        isSourceSynchronizationPending = false
        if !hasPendingWriterLease {
            installedDocument.reportPendingSource(
                EditorDocumentPendingSourceEvent.synchronized, installationID: documentBindingInstallationID
            )
        }
        scheduleDeferredDocumentTransitionRetry()
    }

    private func withWriterAuthorizedTextMutation<Result>(in textView: STTextView, _ mutation: () -> Result) -> Result {
        let outermost = writerAuthorizedTextMutationDepth == 0
        if outermost { writerAuthorizedTextView = textView }
        writerAuthorizedTextMutationDepth += 1
        defer {
            writerAuthorizedTextMutationDepth -= 1
            if outermost { writerAuthorizedTextView = nil }
        }
        return mutation()
    }

    private func requestWriterActivation(
        in textView: STTextView,
        retryingAfterSynchronization: Bool = false
    ) -> Bool {
        guard let result = installedDocument.requestWriterActivation(
            installationID: documentBindingInstallationID
        ) else { return true }
        switch result {
        case let .activated(snapshot):
            installedDocument.synchronizeSourceSnapshot(snapshot)
            isNativeSourceSynchronized = true
            return true
        case let .synchronize(snapshot):
            let isExactBase = nativeTextMatches(textView, snapshot.source)
            if !isExactBase { applyReconciledSource(snapshot.source, replacing: "", in: textView) }
            installedDocument.synchronizeSourceSnapshot(snapshot)
            isNativeSourceSynchronized = true
            settleSourceSynchronizationPending()
            scheduleDeferredDocumentTransitionRetry()
            guard isExactBase, !retryingAfterSynchronization else { return false }
            return requestWriterActivation(in: textView, retryingAfterSynchronization: true)
        case let .rejected(snapshot):
            if !nativeTextMatches(textView, snapshot.source) {
                applyReconciledSource(snapshot.source, replacing: "", in: textView)
            }
            installedDocument.synchronizeSourceSnapshot(snapshot)
            isNativeSourceSynchronized = true
            settleSourceSynchronizationPending()
            scheduleDeferredDocumentTransitionRetry()
            return false
        case .released, .releaseRejected:
            assertionFailure("Writer activation returned a release result")
            return false
        }
    }

    func textViewWillChangeText(_ notification: Notification) {
        guard !isUpdating else { return }
        if let textView = notification.object as? MarkdownSTTextView {
            textView.capturePotentialMarkedTextReplacementRange(textView.selectedRange())
        }
        isNativeSourceSynchronized = false
        isUserEditing = true
        scheduleUserEditingReset()
    }

    func textViewDidChangeText(_ notification: Notification) {
        guard !isUpdating, let textView = notification.object as? STTextView else { return }
        isUserEditing = true
        scheduleUserEditingReset()
        syncTextFromTextViewIfNeeded(textView)
        if let textView = textView as? MarkdownSTTextView {
            imageThumbnailPresentationController.documentTextDidChange(in: textView)
            textView.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            scheduleMarkedTextReplacementRangeCleanup(for: textView)
            scheduleDirectHighlight(in: textView)
        }
        reportVisibleRangeIfNeeded(in: textView)
        schedulePendingNavigationAfterInput(in: textView)
    }

    func textView(_ textView: STTextView, willChangeTextIn affectedCharRange: NSTextRange, replacementString: String) {
        guard let textView = textView as? MarkdownSTTextView else { return }
        let range = NSRange(affectedCharRange, in: textView.textContentManager)
        textView.lineIndexCache.textWillChange(in: range, replacementString: replacementString)
        guard !isUpdating else { return }
        textView.confirmPotentialMarkedTextReplacementRange(range)
    }

    func textView(
        _ textView: STTextView,
        shouldChangeTextIn affectedCharRange: NSTextRange,
        replacementString: String?
    ) -> Bool {
        guard !isUpdating else { return true }
        if editingBehaviorGuard.isApplying { return authorizeReentrantReplacement(in: textView) }
        let fileKind = commandProxy?.currentFileKind() ?? .markdown
        let selection = NSRange(affectedCharRange, in: textView.textContentManager)
        (textView as? MarkdownSTTextView)?.capturePotentialMarkedTextReplacementRange(selection)
        let shouldTriggerCompletion = replacementString.map {
            EditorCompletionSupport.shouldTriggerCompletion(
                replacementString: $0,
                emojiShortcodePrefixBeforeChange: EditorCompletionSupport.emojiShortcodePrefixBeforeSelection(
                    in: textView, selection: selection
                ),
                fileKind: fileKind
            )
        } ?? false
        let proposal = EditingBehaviorsSupport.proposedChange(
            in: textView, affectedRange: affectedCharRange, replacementString: replacementString,
            fileKind: fileKind, editingGuard: editingBehaviorGuard
        )
        return applyProposedChange(proposal, to: textView, triggerCompletion: shouldTriggerCompletion)
    }

    private func authorizeReentrantReplacement(in textView: STTextView) -> Bool {
        guard writerAuthorizedTextMutationDepth > 0, writerAuthorizedTextView === textView else {
            (textView as? MarkdownSTTextView)?.discardUnconfirmedMarkedTextReplacementRange()
            return false
        }
        isUserEditing = true
        scheduleUserEditingReset()
        return true
    }

    private func applyProposedChange(
        _ proposedBehavior: EditingBehaviorProposal, to textView: STTextView, triggerCompletion: Bool
    ) -> Bool {
        if case .selectionOnly = proposedBehavior {
            (textView as? MarkdownSTTextView)?.discardUnconfirmedMarkedTextReplacementRange()
            return EditingBehaviorsSupport.apply(proposedBehavior, to: textView, editingGuard: editingBehaviorGuard)
        }
        guard preflightTextMutation(in: textView, allowsPendingStalePublication: true) else {
            (textView as? MarkdownSTTextView)?.discardUnconfirmedMarkedTextReplacementRange()
            return false
        }
        isUserEditing = true
        scheduleUserEditingReset()
        let allowNative = applyPreflightedEditingBehavior(proposedBehavior, to: textView)
        if triggerCompletion { requestCompletion(afterApplyingChangeIn: textView) }
        if !allowNative { (textView as? MarkdownSTTextView)?.discardUnconfirmedMarkedTextReplacementRange() }
        return allowNative
    }

    func textView(_ textView: STTextView, didChangeTextIn _: NSTextRange, replacementString _: String) {
        guard !isUpdating else { return }
        isUserEditing = true
        scheduleUserEditingReset()
        syncTextFromTextViewIfNeeded(textView)
        if let textView = textView as? MarkdownSTTextView {
            imageThumbnailPresentationController.documentTextDidChange(in: textView)
            textView.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            scheduleMarkedTextReplacementRangeCleanup(for: textView)
            scheduleDirectHighlight(in: textView)
        }
        schedulePendingNavigationAfterInput(in: textView)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !isUpdating, let textView = notification.object as? STTextView else { return }
        let didSync = syncTextFromTextViewIfNeeded(textView)
        if didSync {
            isUserEditing = true
            scheduleUserEditingReset()
            if let textView = textView as? MarkdownSTTextView {
                imageThumbnailPresentationController.documentTextDidChange(in: textView)
            }
        }
        if let textView = textView as? MarkdownSTTextView {
            textView.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            scheduleMarkedTextReplacementRangeCleanup(for: textView)
            if didSync || highlightConfiguration?.developmentPresentation.enablesInlineFoldReveal == true {
                scheduleDirectHighlight(in: textView)
            }
        }
        publishObservedSelection(textView.selectedRange())
        scrollProxy?.emitVisibleLine(containingUTF16Offset: textView.selectedRange().location, in: textView)
        reportVisibleRangeIfNeeded(in: textView)
        schedulePendingNavigationAfterInput(in: textView)
    }
}
