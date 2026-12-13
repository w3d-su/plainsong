import Foundation
import MarkdownCore

@MainActor
extension AppState {
    /// The banner belongs to the registry. Its home and the window showing the copy can differ.
    private var shownOperationRecovery: (session: DocumentSession, recovery: WorkspaceMutationRecoveryContext)? {
        for window in registry.connectedWindows {
            let session = window.shownSession
            if let id = workspaceMutationRecoveryIDBySession[ObjectIdentifier(session)],
               let recovery = workspaceMutationRecoveries[id]
            {
                return (session, recovery)
            }
        }
        return nil
    }

    func refreshWorkspaceMutationReconciliationPrompt() {
        let shown = shownOperationRecovery
        if let recovery = shown?.recovery ?? nextWorkspaceMutationRecovery() {
            let secondaryAction: WorkspaceMutationRecoverySecondaryAction =
                if shown != nil {
                    .keepEditorCopy
                } else if !recovery.remainingSessions.isEmpty {
                    .showEditorCopy
                } else {
                    .stopTracking
                }
            workspaceMutationReconciliationPrompt = WorkspaceMutationReconciliationPrompt(
                recoveryID: recovery.id,
                operation: recovery.operation,
                sourceURL: recovery.sourceURL,
                secondaryAction: secondaryAction
            )
            return
        }
        workspaceMutationReconciliationPrompt = textRecoveryPrompt()
    }

    private func textRecoveryPrompt() -> WorkspaceMutationReconciliationPrompt? {
        let windows = registry.connectedWindows
        for window in windows {
            guard let textRecovery = workspaceMutationTextRecoveryContexts[ObjectIdentifier(window.shownSession)],
                  textRecovery.requiresExplicitStopTracking
            else { continue }
            return WorkspaceMutationReconciliationPrompt(
                recoveryID: textRecovery.recoveryID,
                operation: .textRecovery,
                sourceURL: textRecovery.originalURL,
                secondaryAction: .stopTracking
            )
        }
        // Do not cover a displayed copy's Save Copy / Close controls with the next copy.
        guard !windows.contains(where: { isActionableWorkspaceMutationTextRecoverySession($0.shownSession) }),
              let textRecoverySession = nextWorkspaceMutationTextRecoverySession(),
              let textRecovery = workspaceMutationTextRecoveryContexts[
                  ObjectIdentifier(textRecoverySession)
              ]
        else {
            return nil
        }
        return WorkspaceMutationReconciliationPrompt(
            recoveryID: textRecovery.recoveryID,
            operation: .textRecovery,
            sourceURL: textRecovery.originalURL,
            secondaryAction: .showEditorCopy
        )
    }

    func reconcileCurrentWorkspaceMutationRecovery() {
        guard let recoveryID =
            workspaceMutationReconciliationPrompt?.recoveryID
                ?? shownOperationRecovery?.recovery.id
                ?? nextWorkspaceMutationRecovery()?.id
        else {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        guard let recovery = workspaceMutationRecoveries[recoveryID] else {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        if let pendingSession = recovery.remainingSessions.first(where: {
            hasPendingEditorSource(for: $0)
        }) {
            present(
                AppStateError.pendingEditorSource(
                    sessionStateURL(for: pendingSession)
                        ?? pendingSession.fileURL
                        ?? recovery.sourceURL
                ),
                title: "Could Not Reconcile Workspace Item"
            )
            return
        }

        do {
            try beginWorkspaceNamespaceMutation(
                recovery.remainingSessions,
                allowingExistingRecovery: true
            )
        } catch {
            present(error, title: "Could Not Reconcile Workspace Item")
            return
        }

        let completion: WorkspaceReconciliationResult
        do {
            completion = try reconcileWorkspaceMutationRecovery(id: recoveryID)
        } catch {
            endWorkspaceNamespaceMutation(recovery.remainingSessions)
            drainWorkspaceMutationRefreshIfNeeded()
            present(error, title: "Could Not Reconcile Workspace Item")
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        endWorkspaceNamespaceMutation(recovery.remainingSessions)
        drainWorkspaceMutationRefreshIfNeeded()

        resumeReconciledWorkspaceWork(completion)
        promoteNextWorkspaceMutationRecoverySessionIfNeeded()
    }

    private func resumeReconciledWorkspaceWork(_ completion: WorkspaceReconciliationResult) {
        switch completion {
        case .creation:
            break
        case let .relocation(records):
            resumeWorkspaceRelocationWork(records)
            inspectReconciledWorkspaceSessions(records.map(\.session))
        case let .trashRestored(records):
            resumeWorkspaceTrashWork(records)
            inspectReconciledWorkspaceSessions(records.map(\.session))
        case let .trashFinished(records):
            resumeWorkspaceTrashWork(records)
        }
    }

    func performWorkspaceMutationRecoverySecondaryAction() {
        guard let prompt = workspaceMutationReconciliationPrompt else {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        if prompt.operation == .textRecovery {
            performTextRecoveryAction(prompt)
            return
        }
        guard let recovery = workspaceMutationRecoveries[prompt.recoveryID] else {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        switch prompt.secondaryAction {
        case .keepEditorCopy:
            keepCurrentWorkspaceMutationEditorCopy()
        case .showEditorCopy:
            guard let session = recovery.remainingSessions.first else {
                refreshWorkspaceMutationReconciliationPrompt()
                return
            }
            guard !focusOtherWindowShowing(session) else { return }
            showRecoverySession(session)
        case .stopTracking:
            guard recovery.remainingSessions.isEmpty else {
                refreshWorkspaceMutationReconciliationPrompt()
                return
            }
            do {
                try releaseWorkspaceMutationRecovery(id: recovery.id)
            } catch {
                present(error, title: "Could Not Stop Tracking Workspace Recovery")
                return
            }
            drainWorkspaceMutationRefreshIfNeeded()
            promoteNextWorkspaceMutationRecoverySessionIfNeeded()
        }
    }

    private func performTextRecoveryAction(_ prompt: WorkspaceMutationReconciliationPrompt) {
        guard let session = workspaceMutationTextRecoverySessions[prompt.recoveryID] else {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        switch prompt.secondaryAction {
        case .stopTracking:
            stopTrackingWorkspaceMutationTextRecovery(for: session)
        case .keepEditorCopy, .showEditorCopy:
            guard !focusOtherWindowShowing(session) else { return }
            showRecoverySession(session)
        }
    }

    private func showRecoverySession(_ session: DocumentSession) {
        setCurrentDocument(session)
        // The previous shown document is countable now. Trim before the next access.
        reconcileSessionPolicyAfterEditorLeaseChange()
        restoreRecoveryPrompt(for: session)
    }

    func keepCurrentWorkspaceMutationEditorCopy() {
        guard let (session, recovery) = shownOperationRecovery,
              recovery.id == workspaceMutationReconciliationPrompt?.recoveryID,
              let oldURL = sessionStateURL(for: session)
        else {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }

        do {
            try persistWorkspaceMutationTextRecovery(for: session)
            try releaseWorkspaceMutationRecoverySession(session)
        } catch {
            present(error, title: "Could Not Preserve Recovery Copy")
            return
        }
        discardEditorImageAssetDocumentAuthority(for: session)
        markSessionDetachedFromMissingFile(session, url: oldURL)
        refreshWorkspaceMutationReconciliationPrompt()
        restoreRecoveryPrompt(for: session)
    }

    func promoteNextWorkspaceMutationRecoverySessionIfNeeded() {
        guard workspaceMutationRecoveryIDBySession[ObjectIdentifier(shownSession)] == nil
        else {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        if isActionableWorkspaceMutationTextRecoverySession(shownSession) {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        if let recovery = nextWorkspaceMutationRecovery() {
            // WD1: a recovery copy another window already shows stays there.
            if let nextSession = recovery.remainingSessions.first,
               otherWindowShowingFile(location: nil, fileURL: nil, identity: nil, session: nextSession) == nil
            {
                showRecoverySession(nextSession)
            } else {
                refreshWorkspaceMutationReconciliationPrompt()
            }
            return
        }
        if let nextSession = nextWorkspaceMutationTextRecoverySession() {
            // WD1: a recovery copy another window already shows stays there.
            guard otherWindowShowingFile(location: nil, fileURL: nil, identity: nil, session: nextSession) == nil
            else {
                refreshWorkspaceMutationReconciliationPrompt()
                return
            }
            showRecoverySession(nextSession)
            return
        }
        refreshWorkspaceMutationReconciliationPrompt()
        restoreWorkspaceMutationTextRecoveryIfNeeded()
    }
}
