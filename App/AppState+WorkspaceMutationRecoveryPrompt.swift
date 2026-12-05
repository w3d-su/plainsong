import Foundation
import MarkdownCore

@MainActor
extension AppState {
    func refreshWorkspaceMutationReconciliationPrompt() {
        let sessionIdentity = ObjectIdentifier(shownSession)
        let recovery: WorkspaceMutationRecoveryContext? =
            workspaceMutationRecoveryIDBySession[sessionIdentity]
                .flatMap { workspaceMutationRecoveries[$0] }
                ?? nextWorkspaceMutationRecovery()
        if let recovery {
            let secondaryAction: WorkspaceMutationRecoverySecondaryAction =
                if workspaceMutationRecoveryIDBySession[sessionIdentity] == recovery.id {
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
        workspaceMutationReconciliationPrompt = textRecoveryPrompt(for: sessionIdentity)
    }

    private func textRecoveryPrompt(for sessionIdentity: ObjectIdentifier) -> WorkspaceMutationReconciliationPrompt? {
        if let textRecovery = workspaceMutationTextRecoveryContexts[sessionIdentity],
           textRecovery.requiresExplicitStopTracking
        {
            return WorkspaceMutationReconciliationPrompt(
                recoveryID: textRecovery.recoveryID,
                operation: .textRecovery,
                sourceURL: textRecovery.originalURL,
                secondaryAction: .stopTracking
            )
        }
        guard !isActionableWorkspaceMutationTextRecoverySession(shownSession),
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
            workspaceMutationRecoveryIDBySession[ObjectIdentifier(shownSession)]
                ?? workspaceMutationReconciliationPrompt?.recoveryID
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
        let session = shownSession
        let sessionIdentity = ObjectIdentifier(session)
        guard workspaceMutationRecoveryIDBySession[sessionIdentity] != nil,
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
        workspaceMutationReconciliationPrompt = nil
        restoreWorkspaceMutationTextRecoveryIfNeeded()
    }
}
