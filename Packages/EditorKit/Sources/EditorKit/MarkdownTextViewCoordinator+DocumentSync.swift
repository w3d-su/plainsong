import AppKit
import MarkdownCore
import STTextView
import SwiftUI

typealias EditorDeferredInstallationHandler = (
    MarkdownTextViewCoordinator, EditorDocumentTransitionCandidate, MarkdownSTTextView
) -> Void

// MARK: - Document Transition, Installation & Source Reconciliation

@MainActor
extension MarkdownTextViewCoordinator {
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
        deferredRetryTask?.cancel(); deferredRetryTask = nil; deferredCandidate = nil; deferredTextView = nil
    }

    private func publishSelection(_ range: NSRange) {
        guard publishesSelectionBinding else { return }
        selectionPublicationGeneration &+= 1
        guard representableUpdateDepth > 0 else { selection = range; return }
        let gen = selectionPublicationGeneration, docID = currentDocumentIdentity
        let instGen = installedCandidateGeneration
        Task { @MainActor [weak self] in
            guard let self, selectionPublicationGeneration == gen, currentDocumentIdentity == docID,
                  installedCandidateGeneration == instGen else { return }
            selection = range
        }
    }

    func canProveCurrentInstalledSource(for candidate: EditorDocumentTransitionCandidate) -> Bool {
        isNativeSourceSynchronized && !hasPendingWriterLease && isDocumentInstalled
            && documentBinding?.id == candidate.documentBinding?.id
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
        observeNavigationCommand(navigationCommand); cancelDeferredTransition()
        nextCandidateGeneration += 1; preparedDocumentTransitionGeneration = nextCandidateGeneration
        if !isDocumentInstalled { textBinding = text; selectionBinding = selection }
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
            if let tv = textView as? MarkdownSTTextView { deferredCandidate = candidate; deferredTextView = tv }
            return false
        }
        let exact = canProveCurrentInstalledSource(for: candidate) || preparedNativeSourceGeneration == candidate
            .generation
        guard exact || nativeTextMatches(textView, candidate.sourceText, recordingFor: candidate) else { return false }
        cancelDeferredTransition(); preparedNativeSourceGeneration = nil
        let prev = documentBinding
        if currentDocumentIdentity != candidate.documentIdentity || prev?.id != candidate.documentBinding?.id {
            reconciledSourcePresentationGeneration &+= 1; hasDeferredReconciliationPresentation = false
        }
        textBinding = candidate.text; selectionBinding = candidate.selection
        currentDocumentIdentity = candidate.documentIdentity; documentBinding = candidate.documentBinding
        currentInstalledSourceSnapshot = candidate.sourceSnapshot
        isDocumentInstalled = true; installedCandidateGeneration = candidate.generation
        invalidateDeferredSelectionPublication(); isNativeSourceSynchronized = true
        if prev?.id != candidate.documentBinding?.id {
            applyBindingTransition(revoked: prev, installed: candidate.documentBinding, textView: textView)
        }
        cancelPendingNavigationTasks(); return true
    }

    private func applyBindingTransition(
        revoked: EditorDocumentBindingRegistration?, installed: EditorDocumentBindingRegistration?, textView: STTextView
    ) {
        let instID = documentBindingInstallationID
        if let installed { installed.lifecycle(.installed(.init(bindingID: installed.id, installationID: instID))) }
        if let revoked {
            let pair = EditorDocumentBindingInstallation(bindingID: revoked.id, installationID: instID)
            if let contract = revoked.sourceContract {
                _ = contract.writer(.release(pair)); contract.unregisterSourceSynchronizer(pair)
            }
            revoked.lifecycle(.revoked(pair))
        }
        guard let installed, let contract = installed.sourceContract else { return }
        let pair = EditorDocumentBindingInstallation(bindingID: installed.id, installationID: instID)
        contract.registerSourceSynchronizer(pair) { [weak self, weak textView] snap in
            guard let self, let tv = textView, !hasPendingWriterLease, !tv.hasMarkedText() else { return false }
            let replaced = !nativeTextMatches(tv, snap.source)
            if replaced { assignWholeSource(snap.source, to: tv) }
            currentInstalledSourceSnapshot = snap; text = snap.source
            isNativeSourceSynchronized = true; isUserEditing = false
            if replaced, let md = tv as? MarkdownSTTextView { scheduleDirectHighlight(in: md) }
            return true
        }
    }

    struct InstalledDocumentProxy { let revokeDocumentBinding: @MainActor () -> EditorDocumentBindingRegistration? }

    var installedDocument: InstalledDocumentProxy {
        .init {
            defer { self.documentBinding = nil; self.currentInstalledSourceSnapshot = nil }; return self
                .documentBinding
        }
    }

    func revokeInstalledDocumentBinding() {
        cancelDeferredTransition(); imageAssetInsertionGeneration &+= 1
        if hasPendingWriterLease {
            reportPending(EditorDocumentPendingSourceEvent.abandoned)
            isSourceSynchronizationPending = false; asynchronousTextMutationLeaseCount = 0
        }
        if let (pair, contract) = contractPair() { _ = contract.writer(.release(pair)) }
        guard let reg = documentBinding else { return }
        documentBinding = nil; currentInstalledSourceSnapshot = nil
        let pair = EditorDocumentBindingInstallation(bindingID: reg.id, installationID: documentBindingInstallationID)
        reg.sourceContract?.unregisterSourceSynchronizer(pair); reg.lifecycle(.revoked(pair))
    }

    func scheduleDeferredDocumentTransitionRetry() {
        guard deferredCandidate != nil, let tv = deferredTextView else { return }
        deferredRetryTask?.cancel()
        deferredRetryTask = Task { @MainActor [weak self, weak tv] in
            await Task.yield()
            guard !Task.isCancelled, let self, let tv else { return }
            deferredRetryTask = nil; retryDeferredDocumentTransitionIfPossible(in: tv)
        }
    }

    private func retryDeferredDocumentTransitionIfPossible(in textView: MarkdownSTTextView) {
        guard var candidate = deferredCandidate, deferredTextView === textView,
              candidate.generation == preparedDocumentTransitionGeneration,
              !hasPendingWriterLease, !textView.hasMarkedText() else { return }
        let snap = candidate.documentBinding?.sourceContract?.snapshot()
        candidate.sourceSnapshot = snap; candidate.sourceText = snap?.source ?? candidate.text.wrappedValue
        switch candidate.navigationCommand {
        case .navigate?: break
        default: candidate.requestedSelection = candidate.selection.wrappedValue
        }
        _ = syncTextFromTextViewIfNeeded(textView)
        guard !hasPendingWriterLease, !textView.hasMarkedText() else { return }
        if !canProveCurrentInstalledSource(), !nativeTextMatches(textView, text) {
            guard let settled = documentBinding?.sourceContract?.snapshot() else { cancelDeferredTransition(); return }
            currentInstalledSourceSnapshot = settled; isNativeSourceSynchronized = true
        }
        assignWholeSource(candidate.sourceText, to: textView); preparedNativeSourceGeneration = candidate.generation
        guard finishDocumentTransition(candidate, in: textView) else { return }
        if let install = deferredInstallationHandler {
            install(self, candidate, textView)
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
            await Task.yield(); self?.markedTextCleanupTask = nil
            textView?.clearPotentialMarkedTextReplacementRangeIfUnmarked()
        }
    }

    func canApplyHighlightRevision(_ revision: Int) -> Bool {
        !hasDeferredReconciliationPresentation && (minimumReconciledHighlightRevision.map { revision >= $0 } ?? true)
    }

    func applyReconciledSource(_ source: String, replacing _: String, in textView: STTextView) {
        let cur = textView.selectedRange(), clamped = assignWholeSource(source, to: textView)
        if clamped != cur { publishAppliedSelection(clamped) }
        reconciledSourcePresentationGeneration &+= 1; hasDeferredReconciliationPresentation = false
        let trigger: (() -> Int?)? = invalidateReconciledPresentation.map { fn in { fn() } }
            ?? (highlightConfiguration != nil ? (textView as? MarkdownSTTextView).map { tv in
                { [weak self, weak tv] in self.flatMap { coord in
                    tv.flatMap { coord.scheduleDirectHighlight(in: $0) }
                } }
            } : nil)
        guard let trigger else { minimumReconciledHighlightRevision = nil; return }
        guard representableUpdateDepth > 0 else { minimumReconciledHighlightRevision = trigger(); return }
        hasDeferredReconciliationPresentation = true; let gen = reconciledSourcePresentationGeneration
        Task { @MainActor [weak self] in
            guard let self, reconciledSourcePresentationGeneration == gen else { return }
            hasDeferredReconciliationPresentation = false; minimumReconciledHighlightRevision = trigger()
        }
    }

    @discardableResult
    func assignWholeSource(_ source: String, to textView: STTextView) -> NSRange {
        let cur = textView.selectedRange()
        let preservedFind = appliedFindHighlightDocument == currentDocumentIdentity ? appliedFindMatchHighlight : nil
        isUpdating = true
        textView.text = source
        let clamped = cur.clamped(toLength: (source as NSString).length)
        textView.textSelection = clamped; isUpdating = false
        textElementCacheTrimmer.reset(); lastAppliedHighlightFoldPlan = nil
        appliedFindMatchHighlight = nil; appliedFindMatchHighlightSpan = nil; appliedFindMatchHighlightMaterialisation =
            nil
        if let tv = textView as? MarkdownSTTextView {
            tv.replacePresentationSnapshot = nil; imageThumbnailPresentationController.documentTextDidChange(in: tv)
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
