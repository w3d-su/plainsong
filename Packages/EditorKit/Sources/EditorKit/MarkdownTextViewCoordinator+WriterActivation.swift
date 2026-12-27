import AppKit
import STTextView

@MainActor
extension MarkdownTextViewCoordinator {
    @discardableResult
    func performPreflightedTextMutation(
        in textView: STTextView,
        _ mutation: () -> Void
    ) -> Bool {
        guard !isUpdating,
              preflightTextMutation(in: textView)
        else {
            return false
        }

        withWriterAuthorizedTextMutation(in: textView, mutation)
        return true
    }

    func applyPreflightedEditingBehavior(
        _ proposal: EditingBehaviorProposal,
        to textView: STTextView
    ) -> Bool {
        guard case .textMutation = proposal else {
            return EditingBehaviorsSupport.apply(
                proposal,
                to: textView,
                editingGuard: editingBehaviorGuard
            )
        }

        return withWriterAuthorizedTextMutation(in: textView) {
            EditingBehaviorsSupport.apply(
                proposal,
                to: textView,
                editingGuard: editingBehaviorGuard
            )
        }
    }

    func preflightTextMutation(
        in textView: STTextView,
        allowsPendingStalePublication: Bool = false
    ) -> Bool {
        // A marked source already passed the activation fence when composition began.
        // Its commit must publish from that retained base so App can perform the
        // existing non-overlapping three-way reconciliation.
        if allowsPendingStalePublication,
           isSourceSynchronizationPending,
           !installedDocument.isSourceRevisionCurrent(),
           !replacesSeveralRangesAfterCancelledComposition(in: textView)
        {
            return true
        }

        guard requestWriterActivation(in: textView) else {
            // An equal snapshot bypasses source assignment and its cancellation.
            cancelCompletionRequest(in: textView)
            return false
        }
        return true
    }

    /// A cancelled composition also leaves its base behind. Only a composition
    /// commit may reuse that base with several selections in the view.
    private func replacesSeveralRangesAfterCancelledComposition(in textView: STTextView) -> Bool {
        (textView as? MarkdownSTTextView)?.isCommittingMarkedText != true
            && textView.textLayoutManager.textSelections.flatMap(\.textRanges).count > 1
    }

    /// Undo and Redo replace text without calling shouldChangeText. Rename, Move and an
    /// identical Reload release the writer and keep the text, so ask here or that first
    /// edit is refused and its refusal discards the history.
    func acquireWriterForDirectEdit(in textView: STTextView) {
        let wasPreflighted = isNextNativeEditPreflighted
        isNextNativeEditPreflighted = false
        // STTextView has already chosen the range to replace, so never install another
        // source here. Publication handles a stale revision or a refused activation.
        guard !wasPreflighted,
              writerAuthorizedTextMutationDepth == 0,
              !textView.hasMarkedText(),
              adoptNewerRevisionOfSameSource(in: textView),
              case let .activated(snapshot)? = installedDocument.requestWriterActivation(
                  installationID: documentBindingInstallationID
              )
        else { return }
        acceptWriterActivation(snapshot)
    }

    /// Rename and Move advance App's revision, and Undo can arrive before SwiftUI delivers
    /// it. The whole text is compared only then; at a current revision this is one integer
    /// check. A different source stays uninstalled and its base stays as it was.
    private func adoptNewerRevisionOfSameSource(in textView: STTextView) -> Bool {
        if installedDocument.isSourceRevisionCurrent() { return true }
        guard let current = installedDocument.currentAppSnapshot,
              nativeTextMatches(textView, current.source)
        else { return false }
        installedDocument.synchronizeSourceSnapshot(current)
        return true
    }

    /// Acquires exact installation authority before an asynchronous operation can
    /// create external side effects. The App-owned pending-source fence is also the
    /// persistent writer lease: another installation cannot take the writer until
    /// every overlapping asynchronous mutation and native-source publication settles.
    func beginAsynchronousTextMutationLease(in textView: STTextView) -> Bool {
        guard !isUpdating,
              !isSourceSynchronizationPending,
              preflightTextMutation(in: textView)
        else {
            return false
        }

        let wasPending = hasPendingWriterLease
        asynchronousTextMutationLeaseCount += 1
        if !wasPending {
            installedDocument.reportPendingSource(
                EditorDocumentPendingSourceEvent.began,
                installationID: documentBindingInstallationID
            )
        }
        return true
    }

    func endAsynchronousTextMutationLease() {
        guard asynchronousTextMutationLeaseCount > 0 else { return }
        asynchronousTextMutationLeaseCount -= 1
        guard !hasPendingWriterLease else { return }

        installedDocument.reportPendingSource(
            EditorDocumentPendingSourceEvent.synchronized,
            installationID: documentBindingInstallationID
        )
        scheduleDeferredDocumentTransitionRetry()
    }

    func withWriterAuthorizedTextMutation<Result>(
        in textView: STTextView,
        _ mutation: () -> Result
    ) -> Result {
        let isOutermostMutation = writerAuthorizedTextMutationDepth == 0
        if isOutermostMutation {
            writerAuthorizedTextView = textView
        }
        writerAuthorizedTextMutationDepth += 1
        defer {
            writerAuthorizedTextMutationDepth -= 1
            if isOutermostMutation {
                writerAuthorizedTextView = nil
            }
        }
        return mutation()
    }

    private func requestWriterActivation(
        in textView: STTextView,
        retryingAfterSynchronization: Bool = false
    ) -> Bool {
        let bindingID = installedDocument.installedBindingID
        let prepared = installedDocument.preparedCandidateGeneration
        let installed = installedDocument.installedCandidateGeneration
        guard let result = installedDocument.requestWriterActivation(
            installationID: documentBindingInstallationID
        ) else {
            return true
        }

        // The installation ID belongs to this coordinator. A synchronous transition
        // can restore the same binding or leave a candidate waiting to install.
        // Even a rejection carries a snapshot that belongs to the old generation.
        func isCurrentInstallation() -> Bool {
            installedDocument.installedBindingID == bindingID &&
                installedDocument.preparedCandidateGeneration == prepared &&
                installedDocument.installedCandidateGeneration == installed
        }
        guard isCurrentInstallation() else { return false }

        switch result {
        case let .activated(snapshot):
            acceptWriterActivation(snapshot)
            return true
        case let .synchronize(snapshot):
            // Settling pending source calls the host synchronously. Only a rekey
            // with identical text on the original installation may retry once.
            guard synchronizeWriterActivation(snapshot, in: textView),
                  !retryingAfterSynchronization, isCurrentInstallation()
            else { return false }
            return requestWriterActivation(in: textView, retryingAfterSynchronization: true)
        case let .rejected(snapshot):
            _ = synchronizeWriterActivation(snapshot, in: textView)
            return false
        case .released, .releaseRejected:
            assertionFailure("Writer activation returned a release result")
            return false
        }
    }

    private func acceptWriterActivation(_ snapshot: EditorDocumentSourceSnapshot) {
        // Matching App-owned revisions plus exact installation authorization are
        // constant-time proof for the ordinary native mutation path. The coordinator's
        // buffer was installed from that retained revision, so do not scan it here.
        installedDocument.synchronizeSourceSnapshot(snapshot)
        isNativeSourceSynchronized = true
    }

    private func synchronizeWriterActivation(
        _ snapshot: EditorDocumentSourceSnapshot,
        in textView: STTextView
    ) -> Bool {
        let isExactViewBase = nativeTextMatches(textView, snapshot.source)
        if !isExactViewBase {
            applyReconciledSource(snapshot.source, replacing: "", in: textView)
        }
        installedDocument.synchronizeSourceSnapshot(snapshot)
        isNativeSourceSynchronized = true
        settleSourceSynchronizationPending()
        scheduleDeferredDocumentTransitionRetry()
        return isExactViewBase
    }

    func beginSourceSynchronizationPending() {
        guard !isSourceSynchronizationPending else { return }
        let wasPending = hasPendingWriterLease
        isSourceSynchronizationPending = true
        if !wasPending {
            installedDocument.reportPendingSource(
                EditorDocumentPendingSourceEvent.began,
                installationID: documentBindingInstallationID
            )
        }
    }

    func settleSourceSynchronizationPending() {
        guard isSourceSynchronizationPending else { return }
        isSourceSynchronizationPending = false
        if !hasPendingWriterLease {
            installedDocument.reportPendingSource(
                EditorDocumentPendingSourceEvent.synchronized,
                installationID: documentBindingInstallationID
            )
        }
        scheduleDeferredDocumentTransitionRetry()
    }
}
