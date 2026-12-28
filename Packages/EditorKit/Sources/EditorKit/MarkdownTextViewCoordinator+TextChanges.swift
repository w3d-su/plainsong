import AppKit
import MarkdownCore
import STTextView

// MARK: - Source Sync, Writer Activation & Text Delegate

@MainActor
extension MarkdownTextViewCoordinator {
    @discardableResult
    func syncTextFromTextViewIfNeeded(_ textView: STTextView) -> Bool {
        if (textView as? MarkdownSTTextView)?.isSuppressingMarkedTextRemoval == true || textView.hasMarkedText() {
            isNativeSourceSynchronized = false; setSourceSyncPending(true); return false
        }
        let hasContract = documentBinding?.sourceContract != nil
        if hasContract, isNativeSourceSynchronized, !isSourceSynchronizationPending { return false }
        let storage = MarkdownTextView.textStorage(of: textView)
        if !hasContract, let storage, ExactSourceText.matches(storage: storage.mutableString, source: text) {
            isNativeSourceSynchronized = true; setSourceSyncPending(false); return false
        }
        let newText = storage.flatMap { ExactSourceText.nativeCopy(of: $0.mutableString) }
            ?? storage?.string ?? textView.text ?? ""
        guard let (pair, contract) = contractPair(), let base = currentInstalledSourceSnapshot else {
            text = newText; isNativeSourceSynchronized = true; setSourceSyncPending(false); return true
        }
        switch contract.publish(.init(installation: pair, base: base, source: newText)) {
        case let .accepted(snap, reconciled):
            if reconciled {
                contract.recordFullSourceComparison(.nativeView)
                if !ExactUTF16Text.matches(newText, snap.source) {
                    applyReconciledSource(snap.source, replacing: newText, in: textView)
                }
            }
            currentInstalledSourceSnapshot = snap; text = snap.source
            isNativeSourceSynchronized = true; setSourceSyncPending(false); return true
        case let .rejected(snap):
            let restored = !nativeTextMatches(textView, snap.source)
            if restored { applyReconciledSource(snap.source, replacing: newText, in: textView) }
            currentInstalledSourceSnapshot = snap; isNativeSourceSynchronized = true; setSourceSyncPending(false)
            _ = contract.writer(.release(pair)); scheduleDeferredDocumentTransitionRetry(); return restored
        }
    }

    @discardableResult
    func performPreflightedTextMutation(in textView: STTextView, _ mutation: () -> Void) -> Bool {
        guard !isUpdating, preflightTextMutation(in: textView) else { return false }
        withWriterAuthorizedTextMutation(in: textView, mutation); return true
    }

    func preflightTextMutation(in textView: STTextView, allowsPendingStalePublication: Bool = false) -> Bool {
        if allowsPendingStalePublication, isSourceSynchronizationPending, !isSourceRevisionCurrent() { return true }
        return requestWriterActivation(in: textView)
    }

    func reportPending(_ event: (EditorDocumentBindingInstallation) -> EditorDocumentPendingSourceEvent) {
        if let (pair, contract) = contractPair() { contract.pendingSource(event(pair)) }
    }

    private func setSourceSyncPending(_ pending: Bool) {
        guard isSourceSynchronizationPending != pending else { return }
        let wasPending = hasPendingWriterLease; isSourceSynchronizationPending = pending
        if pending, !wasPending { reportPending(EditorDocumentPendingSourceEvent.began) }
        if !pending {
            if !hasPendingWriterLease { reportPending(EditorDocumentPendingSourceEvent.synchronized) }
            scheduleDeferredDocumentTransitionRetry()
        }
    }

    private func withWriterAuthorizedTextMutation<Result>(in textView: STTextView, _ mutation: () -> Result) -> Result {
        let outermost = writerAuthorizedTextMutationDepth == 0
        if outermost { writerAuthorizedTextView = textView }
        writerAuthorizedTextMutationDepth += 1
        defer { writerAuthorizedTextMutationDepth -= 1; if outermost { writerAuthorizedTextView = nil } }
        return mutation()
    }

    private func requestWriterActivation(in textView: STTextView, retrying: Bool = false) -> Bool {
        guard let (pair, contract) = contractPair(), let base = currentInstalledSourceSnapshot else { return true }
        switch contract.writer(.activate(pair, from: base)) {
        case let .activated(snap):
            currentInstalledSourceSnapshot = snap; isNativeSourceSynchronized = true; return true
        case let .synchronize(snap):
            let exact = reconcileSnapshot(snap, in: textView)
            return exact && !retrying ? requestWriterActivation(in: textView, retrying: true) : false
        case let .rejected(snap):
            _ = reconcileSnapshot(snap, in: textView); return false
        case .released, .releaseRejected:
            assertionFailure("Writer activation returned a release result"); return false
        }
    }

    private func reconcileSnapshot(_ snapshot: EditorDocumentSourceSnapshot, in textView: STTextView) -> Bool {
        let exact = nativeTextMatches(textView, snapshot.source)
        if !exact { applyReconciledSource(snapshot.source, replacing: "", in: textView) }
        currentInstalledSourceSnapshot = snapshot; isNativeSourceSynchronized = true
        setSourceSyncPending(false); scheduleDeferredDocumentTransitionRetry(); return exact
    }

    func textViewWillChangeText(_ notification: Notification) {
        guard !isUpdating else { return }
        if let tv = notification.object as? MarkdownSTTextView {
            tv.capturePotentialMarkedTextReplacementRange(tv.selectedRange())
        }
        isNativeSourceSynchronized = false; isUserEditing = true; scheduleUserEditingReset()
    }

    func textViewDidChangeText(_ notification: Notification) {
        if let tv = notification.object as? STTextView { handleDidChangeText(in: tv, reportViewport: true) }
    }

    func textView(_ textView: STTextView, didChangeTextIn _: NSTextRange, replacementString _: String) {
        handleDidChangeText(in: textView, reportViewport: false)
    }

    private func handleDidChangeText(in textView: STTextView, reportViewport: Bool) {
        guard !isUpdating else { return }
        isUserEditing = true; scheduleUserEditingReset(); syncTextFromTextViewIfNeeded(textView)
        if let tv = textView as? MarkdownSTTextView {
            imageThumbnailPresentationController.documentTextDidChange(in: tv)
            tv.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            scheduleMarkedTextReplacementRangeCleanup(for: tv); scheduleDirectHighlight(in: tv)
        }
        if reportViewport { reportVisibleRangeIfNeeded(in: textView) }
        schedulePendingNavigationAfterInput(in: textView)
    }

    func textView(_ textView: STTextView, willChangeTextIn affectedCharRange: NSTextRange, replacementString: String) {
        guard let tv = textView as? MarkdownSTTextView else { return }
        let range = NSRange(affectedCharRange, in: tv.textContentManager)
        tv.lineIndexCache.textWillChange(in: range, replacementString: replacementString)
        if !isUpdating { tv.confirmPotentialMarkedTextReplacementRange(range) }
    }

    func textView(
        _ textView: STTextView, shouldChangeTextIn affectedCharRange: NSTextRange, replacementString: String?
    ) -> Bool {
        guard !isUpdating else { return true }
        if editingBehaviorGuard.isApplying {
            guard writerAuthorizedTextMutationDepth > 0, writerAuthorizedTextView === textView else {
                (textView as? MarkdownSTTextView)?.discardUnconfirmedMarkedTextReplacementRange(); return false
            }
            isUserEditing = true; scheduleUserEditingReset(); return true
        }
        let fileKind = commandProxy?.fileKind ?? .markdown
        let sel = NSRange(affectedCharRange, in: textView.textContentManager)
        (textView as? MarkdownSTTextView)?.capturePotentialMarkedTextReplacementRange(sel)
        let trigger = replacementString.map {
            EditorCompletionSupport.shouldTriggerCompletion(
                replacementString: $0,
                emojiShortcodePrefixBeforeChange: EditorCompletionSupport.emojiShortcodePrefixBeforeSelection(
                    in: textView, selection: sel
                ), fileKind: fileKind
            )
        } ?? false
        let proposal = EditingBehaviorsSupport.proposedChange(
            in: textView, affectedRange: affectedCharRange, replacementString: replacementString,
            fileKind: fileKind, editingGuard: editingBehaviorGuard
        )
        return applyProposedChange(proposal, to: textView, triggerCompletion: trigger)
    }

    private func applyProposedChange(
        _ proposal: EditingBehaviorProposal, to textView: STTextView, triggerCompletion: Bool
    ) -> Bool {
        let md = textView as? MarkdownSTTextView
        if case .selectionOnly = proposal {
            md?.discardUnconfirmedMarkedTextReplacementRange()
            return EditingBehaviorsSupport.apply(proposal, to: textView, editingGuard: editingBehaviorGuard)
        }
        guard preflightTextMutation(in: textView, allowsPendingStalePublication: true) else {
            md?.discardUnconfirmedMarkedTextReplacementRange(); return false
        }
        isUserEditing = true; scheduleUserEditingReset()
        let run = { EditingBehaviorsSupport.apply(proposal, to: textView, editingGuard: self.editingBehaviorGuard) }
        let allowNative: Bool = if case .textMutation = proposal {
            withWriterAuthorizedTextMutation(in: textView, run)
        } else {
            run()
        }
        if triggerCompletion {
            Task { @MainActor [weak textView] in
                await Task.yield(); if let tv = textView, !tv.hasMarkedText() { tv.complete(nil) }
            }
        }
        if !allowNative { md?.discardUnconfirmedMarkedTextReplacementRange() }
        return allowNative
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !isUpdating, let tv = notification.object as? STTextView else { return }
        let didSync = syncTextFromTextViewIfNeeded(tv)
        if didSync {
            isUserEditing = true; scheduleUserEditingReset()
            if let md = tv as? MarkdownSTTextView { imageThumbnailPresentationController.documentTextDidChange(in: md) }
        }
        if let md = tv as? MarkdownSTTextView {
            md.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            scheduleMarkedTextReplacementRangeCleanup(for: md)
            if didSync || highlightConfiguration?.developmentPresentation.enablesInlineFoldReveal == true {
                scheduleDirectHighlight(in: md)
            }
        }
        publishObservedSelection(tv.selectedRange())
        scrollProxy?.emitVisibleLine(containingUTF16Offset: tv.selectedRange().location, in: tv)
        reportVisibleRangeIfNeeded(in: tv); schedulePendingNavigationAfterInput(in: tv)
    }
}
