import AppKit
import MarkdownCore
import STTextView

struct ProposedCompletionEdit {
    weak var textView: STTextView?
    weak var range: NSTextRange?
    let replacement: String
}

// MARK: - Source Sync, Writer Activation & Text Delegate

@MainActor
extension MarkdownTextViewCoordinator {
    enum NativePublication {
        case accepted, replaced, unchanged, rejected(restored: Bool, preservesHistory: Bool)
    }

    @discardableResult
    func syncTextFromTextViewIfNeeded(_ textView: STTextView) -> Bool {
        guard multiRangeUndo == nil, textView.isEditable || !textView.hasMarkedText() else { return false }
        if (textView as? MarkdownSTTextView)?.isSuppressingMarkedTextRemoval == true || textView.hasMarkedText() {
            isNativeSourceSynchronized = false
            beginSourceSynchronizationPending()
            return false
        }
        if documentBinding?.sourceContract != nil, isNativeSourceSynchronized, !isSourceSynchronizationPending {
            return false
        }
        return switch publishNativeSource(in: textView) {
        case .accepted, .replaced: true
        case .unchanged: false
        case let .rejected(restored, _): restored
        }
    }

    func publishNativeSource(in textView: STTextView) -> NativePublication {
        // SwiftUI compares published strings frequently. Prefer native UTF-8 and
        // preserve the bridged storage string if a surrogate is unpaired.
        let storage = MarkdownTextView.textStorage(of: textView)
        if documentBinding?.sourceContract == nil, let storage,
           ExactSourceText.matches(storage: storage.mutableString, source: text)
        {
            isNativeSourceSynchronized = true
            settleSourceSynchronizationPending()
            return .unchanged
        }
        let newText = storage.flatMap { nativeSourceCache.copy(from: $0) } ?? storage?.string ?? textView.text ?? ""
        guard let (pair, contract) = contractPair(), let base = currentInstalledSourceSnapshot else {
            text = newText
            isNativeSourceSynchronized = true
            settleSourceSynchronizationPending()
            return .accepted
        }
        switch contract.publish(.init(installation: pair, base: base, source: newText)) {
        case let .accepted(snap, reconciled):
            lastNativeEdit = reconciled ? nil : (pair.bindingID, snap.revision)
            if reconciled { contract.recordFullSourceComparison(.nativeView) }
            let replaced = reconciled && !ExactUTF16Text.matches(newText, snap.source)
            if replaced { applyReconciledSource(snap.source, replacing: newText, in: textView) }
            currentInstalledSourceSnapshot = snap
            text = snap.source
            isNativeSourceSynchronized = true
            settleSourceSynchronizationPending()
            return replaced ? .replaced : .accepted
        case let .rejected(snap):
            sourceRejectionGeneration &+= 1
            lastNativeEdit = nil
            let preserves = preserveHistoryForRollback(to: snap, in: textView)
            // Equal text skips whole-source assignment but still ends the rejected edit.
            cancelCompletionRequest(in: textView)
            let restored = !nativeTextMatches(textView, snap.source)
            if restored {
                applyReconciledSource(snap.source, replacing: newText, preservingHistory: preserves, in: textView)
            } else if isChangingNativeText, !preserves { discardSourceHistory(in: textView) }
            currentInstalledSourceSnapshot = snap
            isNativeSourceSynchronized = true
            settleSourceSynchronizationPending()
            _ = contract.writer(.release(pair))
            scheduleDeferredDocumentTransitionRetry()
            return .rejected(restored: restored, preservesHistory: preserves)
        }
    }

    private func preserveHistoryForRollback(
        to snapshot: EditorDocumentSourceSnapshot, in textView: STTextView
    ) -> Bool {
        guard snapshot == currentInstalledSourceSnapshot else { return false }
        // Replace and Replace All have their own registration guard. Undo and Redo already
        // popped an action and must discard the rest of that group.
        if guardedReplacementBase == snapshot || !isChangingNativeText { return true }
        return (textView as? MarkdownSTTextView).map { $0.inputUndo.suppressRejectedInput(in: $0) } ?? false
    }

    @discardableResult
    func performPreflightedTextMutation(in textView: STTextView, _ mutation: () -> Void) -> Bool {
        guard !isUpdating, preflightTextMutation(in: textView) else { return false }
        withWriterAuthorizedTextMutation(in: textView, mutation)
        return true
    }

    /// A marked source already passed the activation fence when composition began. Its commit
    /// publishes from that retained base so App can reconcile it.
    func preflightTextMutation(in textView: STTextView, allowsPendingStalePublication: Bool = false) -> Bool {
        if allowsPendingStalePublication, isSourceSynchronizationPending, !isSourceRevisionCurrent(),
           !replacesSeveralRangesAfterCancelledComposition(in: textView) { return true }
        if requestWriterActivation(in: textView) { return true }
        // An equal snapshot bypasses source assignment and its cancellation.
        cancelCompletionRequest(in: textView)
        return false
    }

    /// A cancelled composition also leaves its base behind. Only a composition commit may
    /// reuse that base with several selections in the view.
    private func replacesSeveralRangesAfterCancelledComposition(in textView: STTextView) -> Bool {
        (textView as? MarkdownSTTextView)?.isCommittingMarkedText != true
            && textView.textLayoutManager.textSelections.flatMap(\.textRanges).count > 1
    }

    /// Undo and Redo replace text without calling shouldChangeText. Rename, Move and an identical
    /// Reload release the writer and keep the text, so ask here or that first edit is refused
    /// and its refusal discards the history.
    private func acquireWriterForDirectEdit(in textView: STTextView) {
        let wasPreflighted = isNextNativeEditPreflighted
        isNextNativeEditPreflighted = false
        // STTextView has already chosen the range to replace, so never install another source
        // here. Publication handles a stale revision or a refused activation.
        guard !wasPreflighted, writerAuthorizedTextMutationDepth == 0, !textView.hasMarkedText(),
              adoptNewerRevisionOfSameSource(in: textView), let (pair, contract) = contractPair(),
              let base = currentInstalledSourceSnapshot,
              case let .activated(snap) = contract.writer(.activate(pair, from: base)) else { return }
        currentInstalledSourceSnapshot = snap
        isNativeSourceSynchronized = true
    }

    /// Rename and Move advance App's revision, and Undo can arrive before SwiftUI delivers it.
    /// The whole text is compared only then; a different source keeps its base as it was.
    private func adoptNewerRevisionOfSameSource(in textView: STTextView) -> Bool {
        if isSourceRevisionCurrent() { return true }
        guard let current = documentBinding?.sourceContract?.snapshot(),
              nativeTextMatches(textView, current.source) else { return false }
        currentInstalledSourceSnapshot = current
        return true
    }

    /// Exact installation authority before an asynchronous operation creates external side effects.
    /// No other installation can take the writer until every overlapping lease and publication settles.
    func beginAsynchronousTextMutationLease(in textView: STTextView) -> Bool {
        guard !isUpdating, !isSourceSynchronizationPending, preflightTextMutation(in: textView) else { return false }
        let wasPending = hasPendingWriterLease
        asynchronousTextMutationLeaseCount += 1
        if !wasPending { reportPending(EditorDocumentPendingSourceEvent.began) }
        return true
    }

    func endAsynchronousTextMutationLease() {
        guard asynchronousTextMutationLeaseCount > 0 else { return }
        asynchronousTextMutationLeaseCount -= 1
        guard !hasPendingWriterLease else { return }
        reportPending(EditorDocumentPendingSourceEvent.synchronized)
        scheduleDeferredDocumentTransitionRetry()
    }

    func reportPending(_ event: (EditorDocumentBindingInstallation) -> EditorDocumentPendingSourceEvent) {
        if let (pair, contract) = contractPair() { contract.pendingSource(event(pair)) }
    }

    func beginSourceSynchronizationPending() {
        guard !isSourceSynchronizationPending else { return }
        let wasPending = hasPendingWriterLease
        isSourceSynchronizationPending = true
        if !wasPending { reportPending(EditorDocumentPendingSourceEvent.began) }
    }

    func settleSourceSynchronizationPending() {
        guard isSourceSynchronizationPending else { return }
        isSourceSynchronizationPending = false
        if !hasPendingWriterLease { reportPending(EditorDocumentPendingSourceEvent.synchronized) }
        scheduleDeferredDocumentTransitionRetry()
    }

    func withWriterAuthorizedTextMutation<Result>(in textView: STTextView, _ mutation: () -> Result) -> Result {
        let outermost = writerAuthorizedTextMutationDepth == 0
        if outermost { writerAuthorizedTextView = textView }
        writerAuthorizedTextMutationDepth += 1
        defer {
            writerAuthorizedTextMutationDepth -= 1
            if outermost { writerAuthorizedTextView = nil }
        }
        return mutation()
    }

    private func requestWriterActivation(in textView: STTextView, retrying: Bool = false) -> Bool {
        guard let (pair, contract) = contractPair(), let base = currentInstalledSourceSnapshot else { return true }
        switch contract.writer(.activate(pair, from: base)) {
        case let .activated(snap):
            currentInstalledSourceSnapshot = snap
            isNativeSourceSynchronized = true
            return true
        case let .synchronize(snap):
            let exact = reconcileSnapshot(snap, in: textView)
            return exact && !retrying ? requestWriterActivation(in: textView, retrying: true) : false
        case let .rejected(snap):
            _ = reconcileSnapshot(snap, in: textView)
            return false
        case .released, .releaseRejected:
            assertionFailure("Writer activation returned a release result")
            return false
        }
    }

    private func reconcileSnapshot(_ snapshot: EditorDocumentSourceSnapshot, in textView: STTextView) -> Bool {
        let exact = nativeTextMatches(textView, snapshot.source)
        if !exact { applyReconciledSource(snapshot.source, replacing: "", in: textView) }
        currentInstalledSourceSnapshot = snapshot
        isNativeSourceSynchronized = true
        settleSourceSynchronizationPending()
        scheduleDeferredDocumentTransitionRetry()
        return exact
    }

    func textViewWillChangeText(_ notification: Notification) {
        let textView = notification.object as? STTextView
        let applyingPair = editingBehaviorGuard.isApplying && completionAfterEdit === textView
        if isUpdating || (proposedCompletion == nil && !applyingPair) { cancelCompletionRequest(in: textView) }
        guard !isUpdating else { return }
        let md = textView as? MarkdownSTTextView
        md?.inputUndo.resumeRegistration()
        if let textView { acquireWriterForDirectEdit(in: textView) }
        isChangingNativeText = true
        if let md { md.capturePotentialMarkedTextReplacementRange(md.selectedRange()) }
        isNativeSourceSynchronized = false
        isUserEditing = true
        scheduleUserEditingReset()
    }

    func textViewDidChangeText(_ notification: Notification) {
        guard !isUpdating, let tv = notification.object as? STTextView else { return }
        defer { isChangingNativeText = false }
        if !tv.isEditable, tv.hasMarkedText(), let view = tv as? MarkdownSTTextView {
            cancelReadOnlyComposition(in: view)
            return
        }
        handleDidChangeText(in: tv, reportViewport: true)
        if multiRangeUndo == nil, completionAfterEdit === tv, !editingBehaviorGuard.isApplying {
            requestCompletion(in: tv)
        }
    }

    func textView(_ textView: STTextView, didChangeTextIn _: NSTextRange, replacementString _: String) {
        // textViewDidChangeText removes a late IME update right after this callback.
        guard textView.isEditable || !textView.hasMarkedText() else { return }
        handleDidChangeText(in: textView, reportViewport: false)
    }

    private func handleDidChangeText(in textView: STTextView, reportViewport: Bool) {
        guard !isUpdating else { return }
        isUserEditing = true
        scheduleUserEditingReset()
        guard multiRangeUndo == nil else { return }
        let didSync = syncTextFromTextViewIfNeeded(textView)
        if let tv = textView as? MarkdownSTTextView {
            imageThumbnailPresentationController.documentTextDidChange(in: tv)
            tv.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            scheduleMarkedTextReplacementRangeCleanup(for: tv)
            // One edit arrives through up to three callbacks; the one that synchronizes the text schedules.
            // Without a visible range the request follows the caret, so later callbacks renew it.
            if didSync || highlightViewport.visibleRange == nil { scheduleDirectHighlight(in: tv) }
        }
        if reportViewport { reportVisibleRangeIfNeeded(in: textView) }
        schedulePendingNavigationAfterInput(in: textView)
    }

    func textView(_ textView: STTextView, willChangeTextIn affectedCharRange: NSTextRange, replacementString: String) {
        if let proposal = proposedCompletion {
            if proposal.textView === textView, proposal.range === affectedCharRange,
               proposal.replacement == replacementString, !textView.hasMarkedText()
            {
                invalidateCompletionItems()
                completionAfterEdit = textView
            } else { cancelCompletionRequest(in: textView) }
        }
        guard let tv = textView as? MarkdownSTTextView else { return }
        let range = NSRange(affectedCharRange, in: tv.textContentManager)
        tv.lineIndexCache.textWillChange(in: range, replacementString: replacementString)
        guard !isUpdating else {
            tv.typedFenceOpener = TypedFenceOpener()
            return
        }
        tv.typedFenceOpener.trackReplacement(
            in: range, with: replacementString, storage: MarkdownTextView.textStorage(of: tv)?.mutableString
        )
        tv.confirmPotentialMarkedTextReplacementRange(range)
    }

    func textView(
        _ textView: STTextView, shouldChangeTextIn affectedCharRange: NSTextRange, replacementString: String?
    ) -> Bool {
        isNextNativeEditPreflighted = false
        // STTextView checks every range before replacing any of them. A single-range behavior
        // could move the selection here and cancel all other carets.
        if multiRangeUndo != nil {
            return authorizeMultiRangeReplacement(affectedCharRange, with: replacementString, in: textView)
        }
        guard !isUpdating else {
            proposedCompletion = nil
            return true
        }
        if editingBehaviorGuard.isApplying {
            // EditingBehaviorGuard alone is not writer proof. Only a coordinator path
            // that completed preflight may authorize this re-entrant replacement.
            guard writerAuthorizedTextMutationDepth > 0, writerAuthorizedTextView === textView else {
                (textView as? MarkdownSTTextView)?.discardUnconfirmedMarkedTextReplacementRange()
                return false
            }
            isUserEditing = true
            scheduleUserEditingReset()
            return true
        }
        proposedCompletion = nil
        let fileKind = commandProxy?.fileKind ?? .markdown
        let sel = NSRange(affectedCharRange, in: textView.textContentManager)
        (textView as? MarkdownSTTextView)?.capturePotentialMarkedTextReplacementRange(sel)
        let trigger = replacementString.map {
            triggersCompletion(typing: $0, at: sel, fileKind: fileKind, in: textView)
        } ?? false
        let proposal = EditingBehaviorsSupport.proposedChange(
            in: textView, affectedRange: affectedCharRange, replacementString: replacementString,
            fileKind: fileKind, editingGuard: editingBehaviorGuard
        )
        let allowNative = applyProposedChange(proposal, to: textView, triggerCompletion: trigger)
        if allowNative, trigger, let replacementString {
            proposedCompletion = .init(textView: textView, range: affectedCharRange, replacement: replacementString)
        }
        return allowNative
    }

    private func triggersCompletion(
        typing replacement: String, at selection: NSRange, fileKind: FileKind, in textView: STTextView
    ) -> Bool {
        if let request = completionRequest, request.selection == selection, replacement.count == 1,
           !replacement.contains(where: \.isWhitespace), request.matches(textView),
           completionTriggerTask?.isCancelled == false || completionTask?.isCancelled == false
           || textView.isCompletionActive
        {
            return EditorCompletionSupport.continuesCompletion(
                with: replacement, kind: (textView as? MarkdownSTTextView)?.completionPresentation?.kind
            )
        }
        return EditorCompletionSupport.shouldTriggerCompletion(
            replacementString: replacement,
            emojiShortcodePrefixBeforeChange: EditorCompletionSupport.emojiShortcodePrefixBeforeSelection(
                in: textView, selection: selection
            ),
            linePrefixBeforeChange: EditorCompletionSupport.linePrefixBeforeSelection(
                in: textView, selection: selection, requiringFence: true
            ),
            fileKind: fileKind
        )
    }

    private func applyProposedChange(
        _ proposal: EditingBehaviorProposal, to textView: STTextView, triggerCompletion: Bool
    ) -> Bool {
        let md = textView as? MarkdownSTTextView
        if case .selectionOnly = proposal {
            cancelCompletionRequest(in: textView)
            md?.discardUnconfirmedMarkedTextReplacementRange()
            return EditingBehaviorsSupport.apply(proposal, to: textView, editingGuard: editingBehaviorGuard)
        }
        guard preflightTextMutation(in: textView, allowsPendingStalePublication: true) else {
            md?.discardUnconfirmedMarkedTextReplacementRange()
            return false
        }
        isUserEditing = true
        scheduleUserEditingReset()
        let run = { EditingBehaviorsSupport.apply(proposal, to: textView, editingGuard: self.editingBehaviorGuard) }
        let allowNative: Bool
        if case .textMutation = proposal {
            if triggerCompletion {
                invalidateCompletionItems()
                completionAfterEdit = textView
            }
            allowNative = withWriterAuthorizedTextMutation(in: textView, run)
        } else {
            allowNative = run()
        }
        if !allowNative {
            if completionAfterEdit === textView { requestCompletion(in: textView) }
            md?.discardUnconfirmedMarkedTextReplacementRange()
        }
        isNextNativeEditPreflighted = allowNative
        return allowNative
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard let tv = notification.object as? STTextView else { return }
        if completionAfterEdit == nil, completionRequest?.matches(tv) != true { cancelCompletionRequest(in: tv) }
        guard !isUpdating, multiRangeUndo == nil, tv.isEditable || !tv.hasMarkedText() else { return }
        let didSync = syncTextFromTextViewIfNeeded(tv)
        if didSync {
            isUserEditing = true
            scheduleUserEditingReset()
            if let md = tv as? MarkdownSTTextView { imageThumbnailPresentationController.documentTextDidChange(in: md) }
        }
        if let md = tv as? MarkdownSTTextView {
            md.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            md.typedFenceOpener.selectionDidChange(to: md.selectedRange())
            scheduleMarkedTextReplacementRangeCleanup(for: md)
            if didSync || highlightConfiguration?.developmentPresentation.enablesInlineFoldReveal == true {
                scheduleDirectHighlight(in: md)
            }
        }
        publishObservedSelection(tv.selectedRange())
        // Scroll sync follows the visible top only. Also reporting the caret line sent the
        // preview two targets per keystroke, and it showed both, one frame apart.
        reportVisibleRangeIfNeeded(in: tv)
        schedulePendingNavigationAfterInput(in: tv)
    }
}
