import AppKit
import MarkdownCore
import STTextView
import SwiftUI

typealias EditorDeferredInstallationHandler = (
    MarkdownTextViewCoordinator,
    EditorDocumentTransitionCandidate,
    MarkdownSTTextView
) -> Void

@MainActor
struct EditorDocumentTransitionState {
    fileprivate var preparedNativeSourceGeneration: UInt64?
    fileprivate var deferredCandidate: EditorDocumentTransitionCandidate?
    fileprivate weak var deferredTextView: MarkdownSTTextView?
    fileprivate var retryTask: Task<Void, Never>?
    fileprivate var installationHandler: EditorDeferredInstallationHandler?
}

// MARK: - Document Transition & Installation

@MainActor
extension MarkdownTextViewCoordinator {
    var isInsideRepresentableUpdate: Bool {
        representableUpdateDepth > 0
    }

    var isPreparedDocumentInstalled: Bool {
        installedDocument.isPreparedCandidateInstalled
    }

    func beginRepresentableUpdate() {
        representableUpdateDepth += 1
    }

    func endRepresentableUpdate() {
        precondition(representableUpdateDepth > 0); representableUpdateDepth -= 1
    }

    func invalidateDeferredSelectionPublication() {
        selectionPublicationGeneration &+= 1
    }

    func publishAppliedSelection(_ range: NSRange) {
        publishSelection(range)
    }

    func publishObservedSelection(_ range: NSRange) {
        publishSelection(range)
    }

    private func publishSelection(_ range: NSRange) {
        guard publishesSelectionBinding else { return }
        selectionPublicationGeneration &+= 1
        let publicationGeneration = selectionPublicationGeneration
        let documentIdentity = currentDocumentIdentity
        let installedCandidateGeneration = installedDocument.installedCandidateGeneration
        guard isInsideRepresentableUpdate else {
            selection = range
            return
        }
        Task { @MainActor [weak self] in
            guard let self,
                  selectionPublicationGeneration == publicationGeneration,
                  currentDocumentIdentity == documentIdentity,
                  installedDocument.installedCandidateGeneration == installedCandidateGeneration
            else { return }
            selection = range
        }
    }

    func canProveCurrentInstalledSource(for candidate: EditorDocumentTransitionCandidate) -> Bool {
        isNativeSourceSynchronized && !hasPendingWriterLease && installedDocument.canProveCurrentSource(for: candidate)
    }

    func canProveCurrentInstalledSource() -> Bool {
        installedDocument.hasSourceContract && isNativeSourceSynchronized
            && !hasPendingWriterLease && installedDocument.isSourceRevisionCurrent()
    }

    func nativeTextMatches(
        _ textView: STTextView,
        _ source: String,
        recordingFor candidate: EditorDocumentTransitionCandidate? = nil
    ) -> Bool {
        if let candidate {
            candidate.recordFullSourceComparison(.nativeView)
        } else {
            installedDocument.recordFullSourceComparison(.nativeView)
        }
        return MarkdownTextView.plainTextMatches(textView, source)
    }

    func nativeSourceStringMatches(_ nativeSource: String, _ appSource: String) -> Bool {
        installedDocument.recordFullSourceComparison(.nativeView)
        return ExactUTF16Text.matches(nativeSource, appSource)
    }

    func notePreparedNativeSource(_ candidate: EditorDocumentTransitionCandidate) {
        documentTransition.preparedNativeSourceGeneration = candidate.generation
    }

    func prepareDocumentTransition(
        text: Binding<String>,
        selection: Binding<NSRange?>,
        documentIdentity: EditorDocumentIdentity?,
        documentBindingID: EditorDocumentBindingID? = nil,
        onDocumentBindingLifecycle: ((EditorDocumentBindingLifecycleEvent) -> Void)? = nil,
        documentSourceContract: EditorDocumentSourceContract? = nil,
        navigationCommand: EditorNavigationCommand?,
        in textView: STTextView
    ) -> EditorDocumentTransitionCandidate {
        observeNavigationCommand(navigationCommand)
        cancelDeferredDocumentTransition()
        let candidate = installedDocument.prepare(
            text: text,
            selection: selection,
            documentIdentity: documentIdentity,
            documentBinding: EditorDocumentBindingRegistration(
                id: documentBindingID, lifecycle: onDocumentBindingLifecycle, sourceContract: documentSourceContract
            ),
            navigationCommand: navigationCommand
        )
        if installedDocument.isInstalled, !hasPendingWriterLease, !textView.hasMarkedText(),
           !canProveCurrentInstalledSource(for: candidate)
        {
            isUserEditing = false
        }
        return candidate
    }

    @discardableResult
    func finishDocumentTransition(
        _ candidate: EditorDocumentTransitionCandidate,
        in textView: STTextView
    ) -> EditorDocumentInstallation? {
        guard candidate.generation == installedDocument.preparedCandidateGeneration else { return nil }
        if hasPendingWriterLease || textView.hasMarkedText() {
            if let textView = textView as? MarkdownSTTextView {
                documentTransition.deferredCandidate = candidate
                documentTransition.deferredTextView = textView
            }
            return nil
        }
        let isExactInstalled = canProveCurrentInstalledSource(for: candidate)
            || documentTransition.preparedNativeSourceGeneration == candidate.generation
        guard isExactInstalled || nativeTextMatches(textView, candidate.sourceText, recordingFor: candidate) else {
            return nil
        }
        cancelDeferredDocumentTransition()
        documentTransition.preparedNativeSourceGeneration = nil
        if currentDocumentIdentity != candidate.documentIdentity
            || installedDocument.installedBindingID != candidate.documentBinding?.id
        {
            invalidateDeferredReconciledSourcePresentation()
        }
        let (installation, bindingTransition) = installedDocument.install(candidate)
        invalidateDeferredSelectionPublication()
        isNativeSourceSynchronized = true
        bindingTransition.notify(installationID: documentBindingInstallationID)
        bindingTransition.updateSourceSynchronizers(
            installationID: documentBindingInstallationID
        ) { [weak self, weak textView] snapshot in
            guard let self, let textView else { return false }
            return synchronizeInstalledSource(snapshot, in: textView)
        }
        cancelPendingNavigationTasks()
        return installation
    }

    func revokeInstalledDocumentBinding() {
        cancelDeferredDocumentTransition()
        imageAssetInsertionGeneration &+= 1
        if hasPendingWriterLease {
            installedDocument.reportPendingSource(
                EditorDocumentPendingSourceEvent.abandoned, installationID: documentBindingInstallationID
            )
            isSourceSynchronizationPending = false
            asynchronousTextMutationLeaseCount = 0
        }
        installedDocument.releaseWriter(installationID: documentBindingInstallationID)
        guard let registration = installedDocument.revokeDocumentBinding() else { return }
        let pair = EditorDocumentBindingInstallation(
            bindingID: registration.id, installationID: documentBindingInstallationID
        )
        registration.sourceContract?.unregisterSourceSynchronizer(pair)
        registration.lifecycle(.revoked(pair))
    }

    func setDeferredDocumentTransitionInstallationHandler(_ handler: @escaping EditorDeferredInstallationHandler) {
        documentTransition.installationHandler = handler
    }

    func detachDeferredDocumentTransitionInstallationHandler() {
        cancelDeferredDocumentTransition()
        documentTransition.installationHandler = nil
    }

    func cancelDeferredDocumentTransition() {
        documentTransition.retryTask?.cancel()
        documentTransition.retryTask = nil
        documentTransition.deferredCandidate = nil
        documentTransition.deferredTextView = nil
    }

    func scheduleDeferredDocumentTransitionRetry() {
        guard documentTransition.deferredCandidate != nil,
              let textView = documentTransition.deferredTextView else { return }
        documentTransition.retryTask?.cancel()
        documentTransition.retryTask = Task { @MainActor [weak self, weak textView] in
            await Task.yield()
            guard !Task.isCancelled, let self, let textView else { return }
            documentTransition.retryTask = nil
            retryDeferredDocumentTransitionIfPossible(in: textView)
        }
    }

    private func retryDeferredDocumentTransitionIfPossible(in textView: MarkdownSTTextView) {
        guard let retained = documentTransition.deferredCandidate,
              documentTransition.deferredTextView === textView,
              retained.generation == installedDocument.preparedCandidateGeneration,
              !hasPendingWriterLease,
              !textView.hasMarkedText()
        else { return }
        let candidate = retained.refreshingSourceSnapshotForRetry()
        _ = syncTextFromTextViewIfNeeded(textView)
        guard !hasPendingWriterLease, !textView.hasMarkedText() else { return }
        // If another window advanced the old document concurrently while input was pending,
        // accept the old document's settled snapshot instead of dropping the user's switch.
        if !canProveCurrentInstalledSource(), !nativeTextMatches(textView, text) {
            if let settled = installedDocument.currentContractSnapshot() {
                installedDocument.synchronizeSourceSnapshot(settled)
                isNativeSourceSynchronized = true
            } else {
                cancelDeferredDocumentTransition()
                return
            }
        }
        assignWholeSource(candidate.sourceText, to: textView)
        notePreparedNativeSource(candidate)
        guard finishDocumentTransition(candidate, in: textView) != nil else { return }
        if let install = documentTransition.installationHandler {
            install(self, candidate, textView)
        } else {
            if let requested = candidate.requestedSelection {
                textView.textSelection = requested.clamped(toLength: (candidate.sourceText as NSString).length)
                selection = textView.selectedRange()
            }
            applyPendingNavigationIfPossible(in: textView)
        }
        isUserEditing = false
    }
}

// MARK: - Source Sync & Writer Activation

@MainActor
extension MarkdownTextViewCoordinator {
    func scheduleMarkedTextReplacementRangeCleanup(for textView: MarkdownSTTextView) {
        guard markedTextCleanupTask == nil else { return }
        markedTextCleanupTask = Task { @MainActor [weak self, weak textView] in
            await Task.yield()
            self?.markedTextCleanupTask = nil
            textView?.clearPotentialMarkedTextReplacementRangeIfUnmarked()
        }
    }

    func canApplyHighlightRevision(_ revision: Int) -> Bool {
        !hasDeferredReconciliationPresentation && (minimumReconciledHighlightRevision.map { revision >= $0 } ?? true)
    }

    func applyReconciledSource(_ source: String, replacing _: String, in textView: STTextView) {
        let currentSelection = textView.selectedRange()
        let clampedSelection = assignWholeSource(source, to: textView)
        if clampedSelection != currentSelection { publishAppliedSelection(clampedSelection) }
        requestReconciledSourcePresentation(in: textView)
    }

    @discardableResult
    func assignWholeSource(_ source: String, to textView: STTextView) -> NSRange {
        let currentSelection = textView.selectedRange()
        let preservedFindRequest = appliedFindHighlightDocument == currentDocumentIdentity
            ? appliedFindMatchHighlight
            : nil
        isUpdating = true
        textView.text = source
        let clampedSelection = currentSelection.clamped(toLength: (source as NSString).length)
        textView.textSelection = clampedSelection
        isUpdating = false
        textElementCacheTrimmer.reset()
        discardPresentationBookkeepingAfterWholeSourceAssignment(in: textView)
        if let preservedFindRequest, let textStorage = MarkdownTextView.textStorage(of: textView) {
            let visibleRange = lastVisibleTextRange
            appliedFindMatchHighlightSpan = EditorFindMatchHighlight.apply(
                preservedFindRequest,
                previous: .init(request: nil, decoratedSpan: nil, materialisation: nil),
                visibleRange: visibleRange,
                to: textStorage
            )
            appliedFindMatchHighlightMaterialisation = EditorFindMatchHighlight.materialisationRange(
                for: visibleRange, storageLength: textStorage.length
            )
            appliedFindMatchHighlight = preservedFindRequest
        }
        return clampedSelection
    }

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

    func synchronizeInstalledSource(_ snapshot: EditorDocumentSourceSnapshot, in textView: STTextView) -> Bool {
        guard !hasPendingWriterLease, !textView.hasMarkedText() else { return false }
        let didReplace = !nativeTextMatches(textView, snapshot.source)
        if didReplace { assignWholeSource(snapshot.source, to: textView) }
        installedDocument.acceptSourceSnapshot(snapshot)
        isNativeSourceSynchronized = true
        isUserEditing = false
        if didReplace, let textView = textView as? MarkdownSTTextView {
            scheduleDirectHighlight(in: textView)
        }
        return true
    }

    func invalidateDeferredReconciledSourcePresentation() {
        reconciledSourcePresentationGeneration &+= 1
        hasDeferredReconciliationPresentation = false
    }

    func requestReconciledSourcePresentation(in textView: STTextView) {
        reconciledSourcePresentationGeneration &+= 1
        hasDeferredReconciliationPresentation = false
        let trigger: (() -> Int?)? = if let custom = invalidateReconciledPresentation {
            { custom() }
        } else if highlightConfiguration != nil, let textView = textView as? MarkdownSTTextView {
            { [weak self, weak textView] in
                guard let self, let textView else { return nil }
                return scheduleDirectHighlight(in: textView)
            }
        } else {
            nil
        }
        guard let trigger else {
            minimumReconciledHighlightRevision = nil
            return
        }
        guard isInsideRepresentableUpdate else {
            minimumReconciledHighlightRevision = trigger()
            return
        }
        hasDeferredReconciliationPresentation = true
        let generation = reconciledSourcePresentationGeneration
        Task { @MainActor [weak self] in
            guard let self, reconciledSourcePresentationGeneration == generation else { return }
            hasDeferredReconciliationPresentation = false
            minimumReconciledHighlightRevision = trigger()
        }
    }
}
