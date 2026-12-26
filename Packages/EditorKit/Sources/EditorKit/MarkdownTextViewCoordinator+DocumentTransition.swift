import AppKit
import MarkdownCore
import STTextView
import SwiftUI

@MainActor
struct EditorDocumentTransitionCandidate {
    let generation: UInt64
    let sourceText: String
    let sourceSnapshot: EditorDocumentSourceSnapshot?
    let requestedSelection: NSRange?
    let navigationCommand: EditorNavigationCommand?
    let text: Binding<String>
    let selection: Binding<NSRange?>
    let documentIdentity: EditorDocumentIdentity?
    let documentBinding: EditorDocumentBindingRegistration?

    func recordFullSourceComparison(_ kind: EditorDocumentSourceFullComparisonKind) {
        documentBinding?.sourceContract?.recordFullSourceComparison(kind)
    }

    func refreshingSourceSnapshotForRetry() -> EditorDocumentTransitionCandidate {
        let currentSnapshot = documentBinding?.sourceContract?.snapshot()
        let refreshedSource = currentSnapshot?.source ?? text.wrappedValue
        let refreshedSelection: NSRange? = if case .navigate? = navigationCommand {
            // A distinct monotonic navigation request owns its exact range. Do not let
            // an unrelated Binding update replace that request while input is pending.
            requestedSelection
        } else {
            selection.wrappedValue
        }
        return EditorDocumentTransitionCandidate(
            generation: generation,
            sourceText: refreshedSource,
            sourceSnapshot: currentSnapshot,
            requestedSelection: refreshedSelection,
            navigationCommand: navigationCommand,
            text: text,
            selection: selection,
            documentIdentity: documentIdentity,
            documentBinding: documentBinding
        )
    }
}

struct EditorDocumentInstallation: Equatable {
    let generation: UInt64
}

@MainActor
struct EditorDocumentBindingRegistration {
    let id: EditorDocumentBindingID
    let lifecycle: (EditorDocumentBindingLifecycleEvent) -> Void
    let sourceContract: EditorDocumentSourceContract?

    init?(
        id: EditorDocumentBindingID?,
        lifecycle: ((EditorDocumentBindingLifecycleEvent) -> Void)?,
        sourceContract: EditorDocumentSourceContract?
    ) {
        if let sourceContract {
            self.id = sourceContract.bindingID
            self.lifecycle = sourceContract.lifecycle
        } else if let id, let lifecycle {
            self.id = id
            self.lifecycle = lifecycle
        } else {
            return nil
        }
        self.sourceContract = sourceContract
    }
}

@MainActor
struct EditorDocumentBindingTransition {
    let revoked: EditorDocumentBindingRegistration?
    let installed: EditorDocumentBindingRegistration?

    func notify(installationID: EditorDocumentBindingInstallationID) {
        if let installed {
            installed.lifecycle(.installed(EditorDocumentBindingInstallation(
                bindingID: installed.id,
                installationID: installationID
            )))
        }
        if let revoked {
            if let sourceContract = revoked.sourceContract {
                _ = sourceContract.writer(.release(EditorDocumentBindingInstallation(
                    bindingID: revoked.id,
                    installationID: installationID
                )))
            }
            revoked.lifecycle(.revoked(EditorDocumentBindingInstallation(
                bindingID: revoked.id,
                installationID: installationID
            )))
        }
    }

    func updateSourceSynchronizers(
        installationID: EditorDocumentBindingInstallationID,
        synchronizer: @escaping EditorDocumentSourceSynchronizer
    ) {
        if let revoked, let sourceContract = revoked.sourceContract {
            sourceContract.unregisterSourceSynchronizer(EditorDocumentBindingInstallation(
                bindingID: revoked.id,
                installationID: installationID
            ))
        }
        if let installed, let sourceContract = installed.sourceContract {
            sourceContract.registerSourceSynchronizer(
                EditorDocumentBindingInstallation(
                    bindingID: installed.id,
                    installationID: installationID
                ),
                synchronizer
            )
        }
    }
}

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

extension MarkdownTextViewCoordinator {
    func canProveCurrentInstalledSource(
        for candidate: EditorDocumentTransitionCandidate
    ) -> Bool {
        isNativeSourceSynchronized &&
            !hasPendingWriterLease &&
            installedDocument.canProveCurrentSource(for: candidate)
    }

    func canProveCurrentInstalledSource() -> Bool {
        installedDocument.hasSourceContract &&
            isNativeSourceSynchronized &&
            !hasPendingWriterLease &&
            installedDocument.isSourceRevisionCurrent()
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

        guard installedDocument.isInstalled,
              !hasPendingWriterLease,
              !textView.hasMarkedText()
        else {
            return candidate
        }

        // Equal App-owned binding/revision plus a synchronized native buffer is the
        // constant-time proof for an ordinary same-document SwiftUI update. A
        // different candidate must take the stale/recovery path below, where the
        // literal native comparison is instrumented before installation.
        if !canProveCurrentInstalledSource(for: candidate) {
            isUserEditing = false
        }
        return candidate
    }

    @discardableResult
    func finishDocumentTransition(
        _ candidate: EditorDocumentTransitionCandidate,
        in textView: STTextView
    ) -> EditorDocumentInstallation? {
        guard candidate.generation == installedDocument.preparedCandidateGeneration else {
            return nil
        }

        let isDeferredByInput = hasPendingWriterLease || textView.hasMarkedText()
        let isExactCandidateInstalled = canProveCurrentInstalledSource(for: candidate) ||
            documentTransition.preparedNativeSourceGeneration == candidate.generation
        guard !isDeferredByInput else {
            if let textView = textView as? MarkdownSTTextView {
                documentTransition.deferredCandidate = candidate
                documentTransition.deferredTextView = textView
            }
            return nil
        }
        guard isExactCandidateInstalled || nativeTextMatches(
            textView,
            candidate.sourceText,
            recordingFor: candidate
        ) else {
            return nil
        }

        cancelDeferredDocumentTransition()
        let sourceReplaced = documentTransition.preparedNativeSourceGeneration == candidate.generation
            && !installedDocument.canProveCurrentSource(for: candidate)
        documentTransition.preparedNativeSourceGeneration = nil
        if currentDocumentIdentity != candidate.documentIdentity
            || installedDocument.installedBindingID != candidate.documentBinding?.id
        {
            // Equal source and caret can skip both replacement and selection callbacks.
            (textView as? MarkdownSTTextView)?.typedFenceOpener = TypedFenceOpener()
            cancelCompletionRequest(in: textView)
            invalidateDeferredReconciledSourcePresentation()
        }
        let (installation, bindingTransition) = installedDocument.install(candidate)
        if bindingTransition.revoked != nil || sourceReplaced {
            discardSourceHistory(in: textView)
        }
        // Any queued selection receipt addressed the binding that was installed before
        // this exact transition. Invalidate it before the new binding can be observed.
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

    /// The installed editor still owns its typed fence after a popup has been dismissed.
    func revokeInstalledDocumentBinding(in textView: STTextView) {
        (textView as? MarkdownSTTextView)?.typedFenceOpener = TypedFenceOpener()
        cancelCompletionRequest(in: textView)
        cancelDeferredDocumentTransition()
        imageAssetInsertionGeneration &+= 1
        if hasPendingWriterLease {
            installedDocument.reportPendingSource(
                EditorDocumentPendingSourceEvent.abandoned,
                installationID: documentBindingInstallationID
            )
            isSourceSynchronizationPending = false
            asynchronousTextMutationLeaseCount = 0
        }
        installedDocument.releaseWriter(installationID: documentBindingInstallationID)
        guard let registration = installedDocument.revokeDocumentBinding() else { return }
        registration.sourceContract?.unregisterSourceSynchronizer(
            EditorDocumentBindingInstallation(
                bindingID: registration.id,
                installationID: documentBindingInstallationID
            )
        )
        registration.lifecycle(.revoked(EditorDocumentBindingInstallation(
            bindingID: registration.id,
            installationID: documentBindingInstallationID
        )))
    }

    var isPreparedDocumentInstalled: Bool {
        installedDocument.isPreparedCandidateInstalled
    }

    func setDeferredDocumentTransitionInstallationHandler(
        _ handler: @escaping EditorDeferredInstallationHandler
    ) {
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
              let textView = documentTransition.deferredTextView
        else {
            return
        }

        documentTransition.retryTask?.cancel()
        documentTransition.retryTask = Task { @MainActor [weak self, weak textView] in
            await Task.yield()
            guard !Task.isCancelled,
                  let self,
                  let textView
            else {
                return
            }
            documentTransition.retryTask = nil
            retryDeferredDocumentTransitionIfPossible(in: textView)
        }
    }

    private func retryDeferredDocumentTransitionIfPossible(
        in textView: MarkdownSTTextView
    ) {
        guard let retainedCandidate = documentTransition.deferredCandidate,
              documentTransition.deferredTextView === textView,
              retainedCandidate.generation == installedDocument.preparedCandidateGeneration,
              !hasPendingWriterLease,
              !textView.hasMarkedText()
        else {
            return
        }
        let candidate = retainedCandidate.refreshingSourceSnapshotForRetry()

        // The old document must be fully published to its still-installed binding before
        // replacing any view state with the destination candidate.
        _ = syncTextFromTextViewIfNeeded(textView)
        guard !hasPendingWriterLease,
              !textView.hasMarkedText()
        else {
            return
        }
        guard canProveCurrentInstalledSource() || nativeTextMatches(textView, text) else {
            assertionFailure("Old document source did not settle before deferred transition retry")
            cancelDeferredDocumentTransition()
            return
        }

        assignWholeSource(candidate.sourceText, to: textView)
        notePreparedNativeSource(candidate)

        guard finishDocumentTransition(candidate, in: textView) != nil else {
            return
        }

        if let install = documentTransition.installationHandler {
            install(self, candidate, textView)
        } else {
            if let requestedSelection = candidate.requestedSelection {
                textView.textSelection = requestedSelection.clamped(
                    toLength: (candidate.sourceText as NSString).length
                )
                selection = textView.selectedRange()
            }
            applyPendingNavigationIfPossible(in: textView)
        }
        isUserEditing = false
    }
}
