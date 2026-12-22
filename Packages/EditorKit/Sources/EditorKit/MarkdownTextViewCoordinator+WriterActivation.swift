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

        return requestWriterActivation(in: textView)
    }

    /// A cancelled composition also leaves its base behind. Typing at several carets
    /// must not publish from it: the first caret installs App's newer source, and the
    /// others would be written at their old offsets there.
    private func replacesSeveralRangesAfterCancelledComposition(in textView: STTextView) -> Bool {
        (textView as? MarkdownSTTextView)?.isCommittingMarkedText != true
            && textView.textLayoutManager.textSelections.flatMap(\.textRanges).count > 1
    }

    /// Paste, text drops, Services, yank and word-case commands ask here before they read
    /// the selection, as typing does in shouldChangeText. A composition publishes from its
    /// retained base.
    func preflightDirectEdit(in textView: STTextView) -> Bool {
        guard !isUpdating, !textView.hasMarkedText() else { return true }
        return preflightTextMutation(in: textView)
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

    private func withWriterAuthorizedTextMutation<Result>(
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
        guard let result = installedDocument.requestWriterActivation(
            installationID: documentBindingInstallationID
        ) else {
            return true
        }

        switch result {
        case let .activated(snapshot):
            acceptWriterActivation(snapshot)
            return true
        case let .synchronize(snapshot):
            return synchronizeWriterActivation(
                snapshot,
                in: textView,
                retryingAfterSynchronization: retryingAfterSynchronization
            )
        case let .rejected(snapshot):
            rejectWriterActivation(snapshot, in: textView)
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
        in textView: STTextView,
        retryingAfterSynchronization: Bool
    ) -> Bool {
        let isExactViewBase = nativeTextMatches(textView, snapshot.source)
        if !isExactViewBase {
            applyReconciledSource(snapshot.source, replacing: "", in: textView)
        }
        installedDocument.synchronizeSourceSnapshot(snapshot)
        isNativeSourceSynchronized = true
        settleSourceSynchronizationPending()
        scheduleDeferredDocumentTransitionRetry()

        // A URL or file-kind rekey can advance the session revision without changing
        // its exact source. Reacquire before the native mutation; content-stale views
        // still reject this event.
        guard isExactViewBase, !retryingAfterSynchronization else {
            return false
        }
        return requestWriterActivation(
            in: textView,
            retryingAfterSynchronization: true
        )
    }

    private func rejectWriterActivation(
        _ snapshot: EditorDocumentSourceSnapshot,
        in textView: STTextView
    ) {
        if !nativeTextMatches(textView, snapshot.source) {
            applyReconciledSource(snapshot.source, replacing: "", in: textView)
        }
        installedDocument.synchronizeSourceSnapshot(snapshot)
        isNativeSourceSynchronized = true
        settleSourceSynchronizationPending()
        scheduleDeferredDocumentTransitionRetry()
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
