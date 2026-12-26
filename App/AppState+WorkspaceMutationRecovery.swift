import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    var workspaceMutationRecoveryBannerPlacement: WorkspaceMutationRecoveryBannerPlacement {
        guard KeyWindowRouter.shared.isHome(self) else { return .hidden }
        if hasWorkspaceMutationRecoveryLoadFailure { return .global }
        guard registry.workspaceMutationReconciliationPrompt != nil else { return .hidden }
        return hasOpenDocument ? .editor : .global
    }

    var hasWorkspaceMutationRecoveryLoadFailure: Bool {
        registry.workspaceMutationOperationRecoveryLoadFailed || registry.workspaceMutationTextRecoveryLoadFailed
    }

    // swiftlint:disable:next identifier_name
    var workspaceMutationRecoveryLoadFailureMessage: String {
        let prefix = switch (
            registry.workspaceMutationOperationRecoveryLoadFailed,
            registry.workspaceMutationTextRecoveryLoadFailed
        ) {
        case (true, true): "Workspace operation and editor-text recovery"
        case (true, false): "Workspace operation recovery"
        case (false, true): "Editor-text recovery"
        case (false, false): ""
        }
        guard !prefix.isEmpty else { return "Workspace recovery is available." }
        return "\(prefix) could not be loaded. " +
            "File access is paused until the unreadable recovery is preserved separately."
    }

    func validateWorkspaceMutationRecoveryStoresLoaded(at url: URL? = nil) throws {
        guard !hasWorkspaceMutationRecoveryLoadFailure else {
            throw AppStateError.workspaceMutationRecoveryUnavailable(
                url ?? workspaceRootURL ?? sessionStateURL(for: shownSession)
                    ?? shownSession.fileURL ?? URL(fileURLWithPath: "/")
            )
        }
    }

    func stopTrackingWorkspaceMutationRecoveryLoadFailure() {
        guard hasWorkspaceMutationRecoveryLoadFailure else { refreshWorkspaceMutationReconciliationPrompt(); return }
        let textLoadHadFailed = registry.workspaceMutationTextRecoveryLoadFailed
        let operationRecordsWerePending = !registry.pendingWorkspaceMutationOperationRecoveryRecords.isEmpty
        do {
            if registry.workspaceMutationOperationRecoveryLoadFailed {
                try registry.workspaceMutationOperationRecoveryStore.quarantineAfterLoadFailure()
                registry.workspaceMutationOperationRecoveryLoadFailed = false
                registry.workspaceMutationOperationRecoveryLoadError = nil
            }
            if registry.workspaceMutationTextRecoveryLoadFailed {
                try registry.workspaceMutationTextRecoveryStore.quarantineAfterLoadFailure()
                registry.workspaceMutationTextRecoveryLoadFailed = false
                registry.workspaceMutationTextRecoveryLoadError = nil
            }
            refreshWorkspaceMutationRecoveryLoadErrors()
            restoreWorkspaceMutationOperationRecoveryIfNeeded()
            if textLoadHadFailed, !operationRecordsWerePending {
                mergeAndPromoteBundledWorkspaceMutationTextRecoveryRecords(
                    from: registry.workspaceMutationOperationRecoveryRecords.values.sorted {
                        $0.updatedAt != $1.updatedAt ? $0.updatedAt < $1.updatedAt : $0.id.uuidString < $1.id.uuidString
                    }
                )
            }
            restoreWorkspaceMutationTextRecoveryIfNeeded()
            if windowState.presentedError?.title == "Could Not Load Workspace Recovery" {
                windowState.presentedError = nil
            }
            refreshWorkspaceMutationReconciliationPrompt()
        } catch {
            refreshWorkspaceMutationRecoveryLoadErrors()
            present(error, title: "Could Not Stop Tracking Workspace Recovery")
        }
    }

    func refreshWorkspaceMutationRecoveryLoadErrors() {
        registry.workspaceMutationRecoveryLoadErrors = [
            registry.workspaceMutationOperationRecoveryLoadError,
            registry.workspaceMutationTextRecoveryLoadError,
        ].compactMap(\.self)
    }

    func workspaceMutationRetainedRecoverySessions() -> [DocumentSession] {
        registry.sessions(from: [.mutationRecovery])
    }

    func nextWorkspaceMutationRecovery() -> WorkspaceMutationRecoveryContext? {
        registry.workspaceMutationRecoveries.values.sorted {
            $0.sourceURL.absoluteString == $1.sourceURL.absoluteString
                ? $0.id.uuidString < $1.id.uuidString
                : $0.sourceURL.absoluteString < $1.sourceURL.absoluteString
        }.first
    }

    func releaseWorkspaceMutationRecoverySession(_ session: DocumentSession) throws {
        let id = ObjectIdentifier(session)
        guard let recoveryID = registry.table[session: id].mutationRecoveryID else {
            registry.setIndeterminateMutation(false, for: id)
            return
        }
        guard let recovery = registry.workspaceMutationRecoveries[recoveryID] else { return }
        let updated: WorkspaceMutationRecoveryContext
        switch recovery {
        case .creation, .unavailable: return
        case var .relocation(relocation):
            relocation.remainingSessionIDs.remove(id)
            updated = .relocation(relocation)
        case var .trash(trash):
            trash.remainingSessionIDs.remove(id)
            updated = .trash(trash)
        }
        try persistWorkspaceMutationRecoveryUpdate(updated)
        registry.table[session: id].mutationRecoveryID = nil
        registry.setIndeterminateMutation(false, for: id)
    }

    func isWorkspaceMutationRecoveryCandidate(
        _ location: WorkspaceFileSystemLocation, excludingRecoveryID: UUID? = nil
    ) -> Bool {
        isWorkspaceMutationRecoveryCandidate(fileURL: location.fileURL, excludingRecoveryID: excludingRecoveryID)
    }

    func isWorkspaceMutationRecoveryCandidate(fileURL: URL, excludingRecoveryID: UUID? = nil) -> Bool {
        registry.workspaceMutationRecoveries.values.contains { recovery in
            guard recovery.id != excludingRecoveryID else { return false }
            if case .unavailable = recovery { return true }
            return recovery.retainedCandidateLocations.contains { candidate in
                guard let candidateRel = try? candidate.rootAuthority.relativePath(forFileURL: fileURL) else {
                    return false
                }
                let caseSensitive = (try? WorkspaceNoFollowItemInspector.parentIsCaseSensitive(of: candidate))
                    ?? (try? WorkspaceNoFollowItemInspector.rootIsCaseSensitive(of: candidate)) ?? false
                let requestedKey = workspaceSaveCopyAliasKey(candidateRel, parentIsCaseSensitive: caseSensitive)
                return workspaceMutationDestination(
                    requestedKey, owns: candidate.relativePath, parentIsCaseSensitive: caseSensitive
                )
            }
        }
    }

    func quarantineWorkspaceMutationSessions(recoveryID: UUID, sessions: [DocumentSession]) {
        for session in sessions {
            let id = ObjectIdentifier(session)
            registry.table[session: id].mutationRecoveryID = recoveryID
            registry.setIndeterminateMutation(true, for: id)
            cancelAutosave(for: session)
            registry.cancelExternalDiskInspectionTask(for: id)
            supersedeExternalResolutionRead(for: session)
            discardEditorImageAssetDocumentAuthority(for: session)
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func reconcileWorkspaceMutationRecovery(id recoveryID: UUID) throws -> WorkspaceReconciliationResult {
        guard let recovery = registry.workspaceMutationRecoveries[recoveryID] else {
            throw WorkspaceMutationError.indeterminateOperation(URL(fileURLWithPath: "/"), .namespaceChanged)
        }
        switch recovery {
        case let .creation(creation): return try reconcileWorkspaceCreation(creation)
        case let .relocation(relocation): return try reconcileWorkspaceRelocation(relocation)
        case let .trash(trash): return try reconcileWorkspaceTrash(trash)
        case let .unavailable(unavailable):
            registry.workspaceMutationRecoveries[recoveryID] = try restoreWorkspaceMutationOperationRecovery(
                unavailable.record
            )
            return try reconcileWorkspaceMutationRecovery(id: recoveryID)
        }
    }

    func releaseWorkspaceMutationRecovery(
        id recoveryID: UUID, knownRecovery: WorkspaceMutationRecoveryContext? = nil
    ) throws {
        guard let recovery = registry.workspaceMutationRecoveries[recoveryID] ?? knownRecovery else { return }
        do {
            try ensureWorkspaceMutationRecoveryTextIsDurable(recovery)
            try removePersistedWorkspaceMutationRecovery(id: recoveryID)
        } catch {
            do { try persistAndInstallWorkspaceMutationRecovery(recovery) } catch {
                registry.workspaceMutationRecoveries[recoveryID] = recovery
            }
            refreshWorkspaceMutationReconciliationPrompt()
            throw error
        }
        clearInstalledWorkspaceMutationRecovery(id: recoveryID, knownRecovery: recovery)
    }

    func clearInstalledWorkspaceMutationRecovery(
        id recoveryID: UUID, knownRecovery: WorkspaceMutationRecoveryContext? = nil
    ) {
        let recovery = registry.workspaceMutationRecoveries[recoveryID] ?? knownRecovery
        registry.workspaceMutationRecoveries[recoveryID] = nil
        for id in recovery?.remainingSessionIDs ?? [] {
            if registry.table[session: id].mutationRecoveryID == recoveryID {
                registry.table[session: id].mutationRecoveryID = nil
            }
            registry.setIndeterminateMutation(false, for: id)
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func refreshWorkspaceMutationReconciliationPrompt() {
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
        if let textRec = registry.table[session: id].textRecoveryContext, textRec.requiresExplicitStopTracking {
            registry.workspaceMutationReconciliationPrompt = WorkspaceMutationReconciliationPrompt(
                recoveryID: textRec.recoveryID, operation: .textRecovery,
                sourceURL: textRec.originalURL, secondaryAction: .stopTracking
            )
            return
        }
        if !isActionableWorkspaceMutationTextRecoverySession(shownSession),
           let nextSession = nextWorkspaceMutationTextRecoverySession(),
           let textRec = registry.table[session: ObjectIdentifier(nextSession)].textRecoveryContext
        {
            registry.workspaceMutationReconciliationPrompt = WorkspaceMutationReconciliationPrompt(
                recoveryID: textRec.recoveryID, operation: .textRecovery,
                sourceURL: textRec.originalURL, secondaryAction: .showEditorCopy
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
            ); return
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
                refreshWorkspaceMutationReconciliationPrompt(); return
            }
            showRecoverySession(session)
        case .stopTracking:
            guard recovery.remainingSessions.isEmpty else {
                refreshWorkspaceMutationReconciliationPrompt(); return
            }
            do { try releaseWorkspaceMutationRecovery(id: recovery.id) } catch { present(
                error,
                title: "Could Not Stop Tracking Workspace Recovery"
            ); return }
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
        do { try persistWorkspaceMutationTextRecovery(for: session)
            try releaseWorkspaceMutationRecoverySession(session)
        } catch { present(error, title: "Could Not Preserve Recovery Copy"); return }
        discardEditorImageAssetDocumentAuthority(for: session)
        markSessionDetachedFromMissingFile(session, url: oldURL)
        refreshWorkspaceMutationReconciliationPrompt()
        restoreRecoveryPrompt(for: session)
    }

    func promoteNextWorkspaceMutationRecoverySessionIfNeeded() {
        guard registry.table[session: ObjectIdentifier(shownSession)].mutationRecoveryID == nil,
              !isActionableWorkspaceMutationTextRecoverySession(shownSession)
        else { refreshWorkspaceMutationReconciliationPrompt(); return }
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
        registry.workspaceMutationReconciliationPrompt = nil
        restoreWorkspaceMutationTextRecoveryIfNeeded()
    }

    func nextWorkspaceMutationTextRecoverySession() -> DocumentSession? {
        registry.workspaceMutationTextRecoverySessions.values
            .filter {
                $0 !== shownSession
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

    private func showRecoverySession(_ session: DocumentSession) {
        setCurrentDocument(session)
        reconcileSessionPolicyAfterEditorLeaseChange()
        restoreRecoveryPrompt(for: session)
    }
}
