import AppKit
import MarkdownCore
import STTextView
import SwiftUI

typealias EditorDeferredInstallationHandler = (
    MarkdownTextViewCoordinator, EditorDocumentTransitionCandidate, _ didAssignWholeSource: Bool, MarkdownSTTextView
) -> Void

// MARK: - Document Transition, Installation & Source Reconciliation

@MainActor
extension MarkdownTextViewCoordinator {
    func beginRepresentableUpdate() {
        representableUpdateDepth += 1
    }

    func endRepresentableUpdate() {
        precondition(representableUpdateDepth > 0)
        representableUpdateDepth -= 1
    }

    func invalidateDeferredSelectionPublication() {
        selectionPublicationGeneration &+= 1
    }

    /// A navigation applied from `updateNSView` must publish its SwiftUI selection binding
    /// on the next main turn. The native selection is already exact; the generation fence
    /// prevents that deferred receipt from overwriting newer user selection.
    func publishAppliedSelection(_ range: NSRange) {
        publishSelection(range)
    }

    func publishObservedSelection(_ range: NSRange) {
        publishSelection(range)
    }

    func contractPair() -> (EditorDocumentBindingInstallation, EditorDocumentSourceContract)? {
        guard let reg = documentBinding, let contract = reg.sourceContract else { return nil }
        return (.init(bindingID: reg.id, installationID: documentBindingInstallationID), contract)
    }

    func isSourceRevisionCurrent() -> Bool {
        guard let snap = currentInstalledSourceSnapshot,
              let cur = documentBinding?.sourceContract?.snapshot() else { return true }
        return snap.revision == cur.revision
    }

    func cancelDeferredTransition() {
        deferredRetryTask?.cancel()
        deferredRetryTask = nil
        deferredCandidate = nil
        deferredTextView = nil
    }

    private func publishSelection(_ range: NSRange) {
        guard publishesSelectionBinding else { return }
        selectionPublicationGeneration &+= 1
        guard representableUpdateDepth > 0 else {
            selection = range
            return
        }
        let gen = selectionPublicationGeneration, docID = currentDocumentIdentity
        let instGen = installedCandidateGeneration
        Task { @MainActor [weak self] in
            guard let self, selectionPublicationGeneration == gen, currentDocumentIdentity == docID,
                  installedCandidateGeneration == instGen else { return }
            selection = range
        }
    }

    func canProveCurrentInstalledSource(for candidate: EditorDocumentTransitionCandidate) -> Bool {
        isNativeSourceSynchronized && !hasPendingWriterLease && installedRevisionMatches(candidate)
    }

    private func installedRevisionMatches(_ candidate: EditorDocumentTransitionCandidate) -> Bool {
        isDocumentInstalled && documentBinding?.id == candidate.documentBinding?.id
            && currentInstalledSourceSnapshot?.revision != nil
            && currentInstalledSourceSnapshot?.revision == candidate.sourceSnapshot?.revision
    }

    func canProveCurrentInstalledSource() -> Bool {
        documentBinding?.sourceContract != nil && isNativeSourceSynchronized
            && !hasPendingWriterLease && isSourceRevisionCurrent()
    }

    func nativeTextMatches(
        _ textView: STTextView, _ source: String, recordingFor candidate: EditorDocumentTransitionCandidate? = nil
    ) -> Bool {
        (candidate?.documentBinding?.sourceContract ?? documentBinding?.sourceContract)?
            .recordFullSourceComparison(.nativeView)
        return MarkdownTextView.plainTextMatches(textView, source)
    }

    func prepareDocumentTransition(
        text: Binding<String>, selection: Binding<NSRange?>, documentIdentity: EditorDocumentIdentity?,
        documentBindingID: EditorDocumentBindingID? = nil,
        onDocumentBindingLifecycle: ((EditorDocumentBindingLifecycleEvent) -> Void)? = nil,
        documentSourceContract: EditorDocumentSourceContract? = nil,
        navigationCommand: EditorNavigationCommand?, in textView: STTextView
    ) -> EditorDocumentTransitionCandidate {
        observeNavigationCommand(navigationCommand)
        cancelDeferredTransition()
        nextCandidateGeneration += 1
        preparedDocumentTransitionGeneration = nextCandidateGeneration
        if !isDocumentInstalled {
            textBinding = text
            selectionBinding = selection
        }
        let reg = EditorDocumentBindingRegistration(
            id: documentBindingID, lifecycle: onDocumentBindingLifecycle, sourceContract: documentSourceContract
        )
        let snap = reg?.sourceContract?.snapshot()
        let candidate = EditorDocumentTransitionCandidate(
            generation: nextCandidateGeneration, sourceText: snap?.source ?? text.wrappedValue, sourceSnapshot: snap,
            requestedSelection: selection.wrappedValue, navigationCommand: navigationCommand, text: text,
            selection: selection, documentIdentity: documentIdentity, documentBinding: reg
        )
        if isDocumentInstalled, !hasPendingWriterLease, !textView.hasMarkedText(),
           !canProveCurrentInstalledSource(for: candidate) { isUserEditing = false }
        return candidate
    }

    @discardableResult
    func finishDocumentTransition(_ candidate: EditorDocumentTransitionCandidate, in textView: STTextView) -> Bool {
        guard candidate.generation == preparedDocumentTransitionGeneration else { return false }
        if hasPendingWriterLease || textView.hasMarkedText() {
            if let tv = textView as? MarkdownSTTextView {
                deferredCandidate = candidate
                deferredTextView = tv
            }
            return false
        }
        let exact = canProveCurrentInstalledSource(for: candidate)
            || preparedNativeSourceGeneration == candidate.generation
        guard exact || nativeTextMatches(textView, candidate.sourceText, recordingFor: candidate) else { return false }
        cancelDeferredTransition()
        let sourceReplaced = preparedNativeSourceGeneration == candidate.generation
            && !installedRevisionMatches(candidate)
        preparedNativeSourceGeneration = nil
        let prev = documentBinding
        if currentDocumentIdentity != candidate.documentIdentity || prev?.id != candidate.documentBinding?.id {
            // Equal source and caret can skip both replacement and selection callbacks.
            (textView as? MarkdownSTTextView)?.typedFenceOpener = TypedFenceOpener()
            cancelCompletionRequest(in: textView)
            reconciledSourcePresentationGeneration &+= 1
            hasDeferredReconciliationPresentation = false
        }
        textBinding = candidate.text
        selectionBinding = candidate.selection
        currentDocumentIdentity = candidate.documentIdentity
        documentBinding = candidate.documentBinding
        currentInstalledSourceSnapshot = candidate.sourceSnapshot
        isDocumentInstalled = true
        installedCandidateGeneration = candidate.generation
        if (prev != nil && prev?.id != candidate.documentBinding?.id) || sourceReplaced {
            discardSourceHistory(in: textView)
        }
        invalidateDeferredSelectionPublication()
        isNativeSourceSynchronized = true
        if prev?.id != candidate.documentBinding?.id {
            applyBindingTransition(revoked: prev, installed: candidate.documentBinding, textView: textView)
        }
        cancelPendingNavigationTasks()
        return true
    }

    private func applyBindingTransition(
        revoked: EditorDocumentBindingRegistration?, installed: EditorDocumentBindingRegistration?, textView: STTextView
    ) {
        let instID = documentBindingInstallationID
        if let installed { installed.lifecycle(.installed(.init(bindingID: installed.id, installationID: instID))) }
        if let revoked {
            let pair = EditorDocumentBindingInstallation(bindingID: revoked.id, installationID: instID)
            if let contract = revoked.sourceContract {
                _ = contract.writer(.release(pair))
                contract.unregisterSourceSynchronizer(pair)
            }
            revoked.lifecycle(.revoked(pair))
        }
        guard let installed, let contract = installed.sourceContract else { return }
        let pair = EditorDocumentBindingInstallation(bindingID: installed.id, installationID: instID)
        contract.registerSourceSynchronizer(pair) { [weak self, weak textView] snap in
            guard let self, let textView else { return false }
            return synchronizeInstalledSource(snap, in: textView)
        }
    }

    /// App's Reload / Keep Mine synchronizer. An unchanged snapshot is only accepted, so selection,
    /// Undo and every presentation attribute stay; different text replaces the source and its history.
    func synchronizeInstalledSource(_ snapshot: EditorDocumentSourceSnapshot, in textView: STTextView) -> Bool {
        guard !hasPendingWriterLease, !textView.hasMarkedText() else { return false }
        let replaced = !nativeTextMatches(textView, snapshot.source)
        if replaced {
            discardSourceHistory(in: textView)
            assignWholeSource(snapshot.source, to: textView)
        }
        currentInstalledSourceSnapshot = snapshot
        text = snapshot.source
        isNativeSourceSynchronized = true
        isUserEditing = false
        if replaced, let md = textView as? MarkdownSTTextView { scheduleDirectHighlight(in: md) }
        return true
    }

    struct InstalledDocumentProxy {
        let installedBindingID: EditorDocumentBindingID?
        let revokeDocumentBinding: @MainActor () -> EditorDocumentBindingRegistration?
    }

    var installedDocument: InstalledDocumentProxy {
        .init(installedBindingID: documentBinding?.id) {
            defer {
                self.documentBinding = nil
                self.currentInstalledSourceSnapshot = nil
            }
            return self.documentBinding
        }
    }

    /// The installed editor still owns its typed fence after a popup has been dismissed.
    func revokeInstalledDocumentBinding(in textView: STTextView) {
        (textView as? MarkdownSTTextView)?.typedFenceOpener = TypedFenceOpener()
        cancelCompletionRequest(in: textView)
        cancelDeferredTransition()
        imageAssetInsertionGeneration &+= 1
        if hasPendingWriterLease {
            reportPending(EditorDocumentPendingSourceEvent.abandoned)
            isSourceSynchronizationPending = false
            asynchronousTextMutationLeaseCount = 0
        }
        if let (pair, contract) = contractPair() { _ = contract.writer(.release(pair)) }
        guard let reg = documentBinding else { return }
        documentBinding = nil
        currentInstalledSourceSnapshot = nil
        let pair = EditorDocumentBindingInstallation(bindingID: reg.id, installationID: documentBindingInstallationID)
        reg.sourceContract?.unregisterSourceSynchronizer(pair)
        reg.lifecycle(.revoked(pair))
    }

    func scheduleDeferredDocumentTransitionRetry() {
        guard deferredCandidate != nil, let tv = deferredTextView else { return }
        deferredRetryTask?.cancel()
        deferredRetryTask = Task { @MainActor [weak self, weak tv] in
            await Task.yield()
            guard !Task.isCancelled, let self, let tv else { return }
            deferredRetryTask = nil
            retryDeferredDocumentTransitionIfPossible(in: tv)
        }
    }

    private func retryDeferredDocumentTransitionIfPossible(in textView: MarkdownSTTextView) {
        guard var candidate = deferredCandidate, deferredTextView === textView,
              candidate.generation == preparedDocumentTransitionGeneration,
              !hasPendingWriterLease, !textView.hasMarkedText() else { return }
        let snap = candidate.documentBinding?.sourceContract?.snapshot()
        candidate.sourceSnapshot = snap
        candidate.sourceText = snap?.source ?? candidate.text.wrappedValue
        switch candidate.navigationCommand {
        case .navigate?: break
        default: candidate.requestedSelection = candidate.selection.wrappedValue
        }
        // The old document must be fully published to its still-installed binding before
        // replacing any view state with the destination candidate.
        _ = syncTextFromTextViewIfNeeded(textView)
        guard !hasPendingWriterLease, !textView.hasMarkedText() else { return }
        let needsAssignment = !canProveCurrentInstalledSource(for: candidate)
            && !nativeTextMatches(textView, candidate.sourceText, recordingFor: candidate)
        if needsAssignment {
            assignWholeSource(candidate.sourceText, to: textView)
            preparedNativeSourceGeneration = candidate.generation
        }
        guard finishDocumentTransition(candidate, in: textView) else { return }
        if let install = deferredInstallationHandler {
            install(self, candidate, needsAssignment, textView)
        } else {
            if let req = candidate.requestedSelection {
                textView.textSelection = req.clamped(toLength: (candidate.sourceText as NSString).length)
                selection = textView.selectedRange()
            }
            applyPendingNavigationIfPossible(in: textView)
        }
        isUserEditing = false
    }

    func scheduleMarkedTextReplacementRangeCleanup(for textView: MarkdownSTTextView) {
        guard markedTextCleanupTask == nil else { return }
        markedTextCleanupTask = Task { @MainActor [weak self, weak textView] in
            await Task.yield()
            guard let self else { return }
            markedTextCleanupTask = nil
            guard !Task.isCancelled, let textView else { return }
            // An input method can end a composition by marking an empty string.
            if textView.hasMarkedText(), textView.markedRange().length == 0 { textView.unmarkText() }
            textView.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            // Escape clears the marked text after its last callback. Without this, Save and
            // autosave would wait for the next key.
            if isSourceSynchronizationPending, !isUpdating, !textView.hasMarkedText(),
               syncTextFromTextViewIfNeeded(textView)
            {
                scheduleDirectHighlight(in: textView)
            }
        }
    }

    /// A captured pre-restore representable value may arrive even after the fresh
    /// parse applied. Keep this floor until the next reconciliation, so it stays raw.
    func canApplyHighlightRevision(_ revision: Int) -> Bool {
        !hasDeferredReconciliationPresentation && (minimumReconciledHighlightRevision.map { revision >= $0 } ?? true)
    }

    /// STTextView's setMarkedText can still receive an in-flight IME callback after input is
    /// disabled. Unmarking removes the provisional text, but an explicit replacement may also
    /// have removed part of the source.
    func cancelReadOnlyComposition(in view: MarkdownSTTextView, discarding context: NSTextInputContext? = nil) {
        guard !isUpdating, !view.isEditable, view.hasMarkedText() else { return }
        let base = currentInstalledSourceSnapshot?.source ?? text, caret = view.markedRange().location
        // The input method may synchronously unmark. Keep its callbacks inside the restoration.
        isUpdating = true
        context?.discardMarkedText()
        if view.hasMarkedText() { view.unmarkText() }
        isUpdating = false
        view.clearPotentialMarkedTextReplacementRangeIfUnmarked()
        let restoredByUnmarking = nativeTextMatches(view, base)
        if !restoredByUnmarking { applyReconciledSource(base, replacing: "", preservingHistory: true, in: view) }
        isNativeSourceSynchronized = true
        isUserEditing = false
        isUpdating = true
        view.textSelection = NSRange(min(caret, base.utf16.count), 0)
        isUpdating = false
        publishAppliedSelection(view.selectedRange())
        // Only a composition that began while editable invalidated the thumbnail plan and could
        // have left a request waiting for marked text to clear.
        if isSourceSynchronizationPending {
            if restoredByUnmarking {
                imageThumbnailPresentationController.documentTextDidChange(in: view)
                if lastAppliedHighlightFoldPlan?.imageRegions.isEmpty == false {
                    requestReconciledSourcePresentation(in: view)
                }
            }
            schedulePendingNavigationAfterInput(in: view)
        }
        settleSourceSynchronizationPending()
        scheduleDeferredDocumentTransitionRetry()
    }
}
