import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    /// The registry has one prompt and only the home window shows it, so it speaks for that window.
    func refreshWorkspaceMutationReconciliationPrompt() {
        if let home = KeyWindowRouter.shared.home(for: registry), home !== self {
            home.refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        let id = ObjectIdentifier(shownSession)
        if let recovery = registry.table[session: id].mutationRecoveryID
            .flatMap({ registry.workspaceMutationRecoveries[$0] })
            ?? nextWorkspaceMutationRecovery()
        {
            let action: WorkspaceMutationRecoverySecondaryAction =
                if registry.table[session: id].mutationRecoveryID == recovery.id {
                    .keepEditorCopy
                } else if !recovery.remainingSessions.isEmpty {
                    .showEditorCopy
                } else {
                    .stopTracking
                }
            registry.workspaceMutationReconciliationPrompt = WorkspaceMutationReconciliationPrompt(
                recoveryID: recovery.id, operation: recovery.operation,
                sourceURL: recovery.sourceURL, secondaryAction: action
            )
            return
        }
        func needsStopTracking(_ session: DocumentSession) -> Bool {
            registry.table[session: ObjectIdentifier(session)].textRecoveryContext?.requiresExplicitStopTracking == true
        }
        // Unsaved text that waits comes before the cleanup that another window's document needs.
        let waiting = isActionableWorkspaceMutationTextRecoverySession(shownSession)
            ? nil : nextWorkspaceMutationTextRecoverySession()
        let offered = needsStopTracking(shownSession) ? shownSession
            : waiting ?? registry.connectedWindows.map(\.shownSession).first(where: needsStopTracking)
        if let offered, let textRec = registry.table[session: ObjectIdentifier(offered)].textRecoveryContext {
            registry.workspaceMutationReconciliationPrompt = WorkspaceMutationReconciliationPrompt(
                recoveryID: textRec.recoveryID, operation: .textRecovery, sourceURL: textRec.originalURL,
                secondaryAction: offered === waiting ? .showEditorCopy : .stopTracking
            )
            return
        }
        registry.workspaceMutationReconciliationPrompt = nil
    }

    func reconcileCurrentWorkspaceMutationRecovery() {
        guard let recoveryID = registry.table[session: ObjectIdentifier(shownSession)].mutationRecoveryID
            ?? registry.workspaceMutationReconciliationPrompt?.recoveryID
            ?? nextWorkspaceMutationRecovery()?.id,
            let recovery = registry.workspaceMutationRecoveries[recoveryID]
        else {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        if let pending = recovery.remainingSessions.first(where: { hasPendingEditorSource(for: $0) }) {
            present(
                AppStateError
                    .pendingEditorSource(sessionStateURL(for: pending) ?? pending.fileURL ?? recovery.sourceURL),
                title: "Could Not Reconcile Workspace Item"
            )
            return
        }
        do { try beginWorkspaceNamespaceMutation(recovery.remainingSessions, allowingExistingRecovery: true) } catch {
            present(
                error,
                title: "Could Not Reconcile Workspace Item"
            )
            return
        }

        let completion: WorkspaceReconciliationResult
        do { completion = try reconcileWorkspaceMutationRecovery(id: recoveryID) } catch {
            endWorkspaceNamespaceMutation(recovery.remainingSessions)
            drainWorkspaceMutationRefreshIfNeeded()
            present(error, title: "Could Not Reconcile Workspace Item")
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        endWorkspaceNamespaceMutation(recovery.remainingSessions)
        drainWorkspaceMutationRefreshIfNeeded()
        switch completion {
        case .creation: break
        case let .relocation(records):
            resumeWorkspaceRelocationWork(records)
            inspectReconciledWorkspaceSessions(records.map(\.session))
        case let .trashRestored(records):
            resumeWorkspaceTrashWork(records)
            inspectReconciledWorkspaceSessions(records.map(\.session))
        case let .trashFinished(records):
            resumeWorkspaceTrashWork(records)
        }
        promoteNextWorkspaceMutationRecoverySessionIfNeeded()
    }

    // swiftlint:disable:next cyclomatic_complexity
    func performWorkspaceMutationRecoverySecondaryAction() {
        guard let prompt = registry.workspaceMutationReconciliationPrompt else {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        if prompt.operation == .textRecovery {
            guard let session = registry.workspaceMutationTextRecoverySessions[prompt.recoveryID] else {
                refreshWorkspaceMutationReconciliationPrompt()
                return
            }
            if prompt.secondaryAction == .stopTracking {
                stopTrackingWorkspaceMutationTextRecovery(for: session)
            } else {
                showRecoverySession(session)
            }
            return
        }
        guard let recovery = registry.workspaceMutationRecoveries[prompt.recoveryID] else {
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
            showRecoverySession(session)
        case .stopTracking:
            guard recovery.remainingSessions.isEmpty else {
                refreshWorkspaceMutationReconciliationPrompt()
                return
            }
            do { try releaseWorkspaceMutationRecovery(id: recovery.id) } catch { present(
                error,
                title: "Could Not Stop Tracking Workspace Recovery"
            )
            return
            }
            drainWorkspaceMutationRefreshIfNeeded()
            promoteNextWorkspaceMutationRecoverySessionIfNeeded()
        }
    }

    func keepCurrentWorkspaceMutationEditorCopy() {
        let session = shownSession
        let id = ObjectIdentifier(session)
        guard registry.table[session: id].mutationRecoveryID != nil, let oldURL = sessionStateURL(for: session) else {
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
        guard registry.table[session: ObjectIdentifier(shownSession)].mutationRecoveryID == nil,
              !isActionableWorkspaceMutationTextRecoverySession(shownSession)
        else {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        if let recovery = nextWorkspaceMutationRecovery() {
            if let next = recovery.remainingSessions.first {
                showRecoverySession(next)
            } else {
                refreshWorkspaceMutationReconciliationPrompt()
            }
            return
        }
        if let next = nextWorkspaceMutationTextRecoverySession() {
            showRecoverySession(next)
            return
        }
        refreshWorkspaceMutationReconciliationPrompt()
        restoreWorkspaceMutationTextRecoveryIfNeeded()
    }

    /// A document that another open window shows is not waiting: its user has it there.
    func nextWorkspaceMutationTextRecoverySession() -> DocumentSession? {
        registry.workspaceMutationTextRecoverySessions.values
            .filter {
                $0 !== shownSession && !isShownInAnotherOpenWindow($0)
                    && registry.table[session: ObjectIdentifier($0)].textRecoveryContext != nil
                    && isActionableWorkspaceMutationTextRecoverySession($0)
            }
            .sorted { first, second in
                let firstPath = registry.table[session: ObjectIdentifier(first)].textRecoveryContext?.originalURL
                    .absoluteString ?? ""
                let secondPath = registry.table[session: ObjectIdentifier(second)].textRecoveryContext?.originalURL
                    .absoluteString ?? ""
                return firstPath < secondPath
            }
            .first
    }

    func inspectReconciledWorkspaceSessions(_ sessions: [DocumentSession]) {
        for session in sessions {
            handleExternalChange(for: session, advancingDiskEvent: false)
        }
        restoreRecoveryPrompt(for: shownSession)
    }

    /// The app-owned window stays connected after it closes, to keep its document for the next scene.
    private func isShownInAnotherOpenWindow(_ session: DocumentSession) -> Bool {
        let closed = KeyWindowRouter.shared.closedOwner(for: registry)?.windowState
        return registry.connectedWindows.contains {
            $0 !== windowState && $0 !== closed && $0.shownSession === session
        }
    }

    private func showRecoverySession(_ session: DocumentSession) {
        setCurrentDocument(session)
        reconcileSessionPolicyAfterEditorLeaseChange()
        restoreRecoveryPrompt(for: session)
    }
}
