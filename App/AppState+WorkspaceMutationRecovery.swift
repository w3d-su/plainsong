import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    var workspaceMutationRecoveryBannerPlacement: WorkspaceMutationRecoveryBannerPlacement {
        guard KeyWindowRouter.shared.isHome(self) else { return .hidden }
        if hasWorkspaceMutationRecoveryLoadFailure { return .global }
        guard workspaceMutationReconciliationPrompt != nil else { return .hidden }
        return hasOpenDocument ? .editor : .global
    }

    var hasWorkspaceMutationRecoveryLoadFailure: Bool {
        workspaceMutationOperationRecoveryLoadFailed || workspaceMutationTextRecoveryLoadFailed
    }

    var workspaceMutationRecoveryLoadFailureMessage: String {
        switch (workspaceMutationOperationRecoveryLoadFailed, workspaceMutationTextRecoveryLoadFailed) {
        case (true, true):
            "Workspace operation and editor-text recovery could not be loaded. " +
                "File access is paused until the unreadable recovery is preserved separately."
        case (true, false):
            "Workspace operation recovery could not be loaded. " +
                "File access is paused until the unreadable recovery is preserved separately."
        case (false, true):
            "Editor-text recovery could not be loaded. " +
                "File access is paused until the unreadable recovery is preserved separately."
        case (false, false):
            "Workspace recovery is available."
        }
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
        guard hasWorkspaceMutationRecoveryLoadFailure else {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        let textLoadHadFailed = workspaceMutationTextRecoveryLoadFailed
        let operationRecordsWerePending = !pendingWorkspaceMutationOperationRecoveryRecords.isEmpty
        do {
            if workspaceMutationOperationRecoveryLoadFailed {
                try workspaceMutationOperationRecoveryStore.quarantineAfterLoadFailure()
                workspaceMutationOperationRecoveryLoadFailed = false
                workspaceMutationOperationRecoveryLoadError = nil
            }
            if workspaceMutationTextRecoveryLoadFailed {
                try workspaceMutationTextRecoveryStore.quarantineAfterLoadFailure()
                workspaceMutationTextRecoveryLoadFailed = false
                workspaceMutationTextRecoveryLoadError = nil
            }
            refreshWorkspaceMutationRecoveryLoadErrors()
            restoreWorkspaceMutationOperationRecoveryIfNeeded()
            if textLoadHadFailed, !operationRecordsWerePending {
                mergeAndPromoteBundledWorkspaceMutationTextRecoveryRecords(
                    from: workspaceMutationOperationRecoveryRecords.values.sorted {
                        $0.updatedAt != $1.updatedAt ? $0.updatedAt < $1.updatedAt : $0.id.uuidString < $1.id.uuidString
                    }
                )
            }
            restoreWorkspaceMutationTextRecoveryIfNeeded()
            if presentedError?.title == "Could Not Load Workspace Recovery" { presentedError = nil }
            refreshWorkspaceMutationReconciliationPrompt()
        } catch {
            refreshWorkspaceMutationRecoveryLoadErrors()
            present(error, title: "Could Not Stop Tracking Workspace Recovery")
        }
    }

    func refreshWorkspaceMutationRecoveryLoadErrors() {
        workspaceMutationRecoveryLoadErrors = [
            workspaceMutationOperationRecoveryLoadError,
            workspaceMutationTextRecoveryLoadError,
        ].compactMap { $0 }
    }

    func workspaceMutationRetainedRecoverySessions() -> [DocumentSession] {
        registry.sessions(from: [.mutationRecovery])
    }

    func nextWorkspaceMutationRecovery() -> WorkspaceMutationRecoveryContext? {
        workspaceMutationRecoveries.values.sorted {
            $0.sourceURL.absoluteString == $1.sourceURL.absoluteString
                ? $0.id.uuidString < $1.id.uuidString
                : $0.sourceURL.absoluteString < $1.sourceURL.absoluteString
        }.first
    }

    func releaseWorkspaceMutationRecoverySession(_ session: DocumentSession) throws {
        let id = ObjectIdentifier(session)
        guard let recoveryID = workspaceMutationRecoveryIDBySession[id] else {
            indeterminateWorkspaceMutationSessions.remove(id)
            return
        }
        guard let recovery = workspaceMutationRecoveries[recoveryID] else { return }
        let updated: WorkspaceMutationRecoveryContext
        switch recovery {
        case .creation, .unavailable: return
        case var .relocation(c): c.remainingSessionIDs.remove(id); updated = .relocation(c)
        case var .trash(c): c.remainingSessionIDs.remove(id); updated = .trash(c)
        }
        try persistWorkspaceMutationRecoveryUpdate(updated)
        workspaceMutationRecoveryIDBySession[id] = nil
        indeterminateWorkspaceMutationSessions.remove(id)
    }

    func isWorkspaceMutationRecoveryCandidate(
        _ location: WorkspaceFileSystemLocation,
        excludingRecoveryID: UUID? = nil
    ) -> Bool {
        isWorkspaceMutationRecoveryCandidate(fileURL: location.fileURL, excludingRecoveryID: excludingRecoveryID)
    }

    func isWorkspaceMutationRecoveryCandidate(fileURL: URL, excludingRecoveryID: UUID? = nil) -> Bool {
        workspaceMutationRecoveries.values.contains { recovery in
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
            workspaceMutationRecoveryIDBySession[id] = recoveryID
            indeterminateWorkspaceMutationSessions.insert(id)
            cancelAutosave(for: session)
            externalDiskInspectionTasks.removeValue(forKey: id)?.task.cancel()
            supersedeExternalResolutionRead(for: session)
            discardEditorImageAssetDocumentAuthority(for: session)
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func reconcileWorkspaceMutationRecovery(id recoveryID: UUID) throws -> WorkspaceReconciliationResult {
        guard let recovery = workspaceMutationRecoveries[recoveryID] else {
            throw WorkspaceMutationError.indeterminateOperation(URL(fileURLWithPath: "/"), .namespaceChanged)
        }
        switch recovery {
        case let .creation(c): return try reconcileWorkspaceCreation(c)
        case let .relocation(r): return try reconcileWorkspaceRelocation(r)
        case let .trash(t): return try reconcileWorkspaceTrash(t)
        case let .unavailable(u):
            workspaceMutationRecoveries[recoveryID] = try restoreWorkspaceMutationOperationRecovery(u.record)
            return try reconcileWorkspaceMutationRecovery(id: recoveryID)
        }
    }

    func releaseWorkspaceMutationRecovery(
        id recoveryID: UUID,
        knownRecovery: WorkspaceMutationRecoveryContext? = nil
    ) throws {
        guard let recovery = workspaceMutationRecoveries[recoveryID] ?? knownRecovery else { return }
        do {
            try ensureWorkspaceMutationRecoveryTextIsDurable(recovery)
            try removePersistedWorkspaceMutationRecovery(id: recoveryID)
        } catch {
            do { try persistAndInstallWorkspaceMutationRecovery(recovery) }
            catch { workspaceMutationRecoveries[recoveryID] = recovery }
            refreshWorkspaceMutationReconciliationPrompt()
            throw error
        }
        clearInstalledWorkspaceMutationRecovery(id: recoveryID, knownRecovery: recovery)
    }

    func clearInstalledWorkspaceMutationRecovery(
        id recoveryID: UUID,
        knownRecovery: WorkspaceMutationRecoveryContext? = nil
    ) {
        let recovery = workspaceMutationRecoveries[recoveryID] ?? knownRecovery
        workspaceMutationRecoveries[recoveryID] = nil
        for id in recovery?.remainingSessionIDs ?? [] {
            if workspaceMutationRecoveryIDBySession[id] == recoveryID {
                workspaceMutationRecoveryIDBySession[id] = nil
            }
            indeterminateWorkspaceMutationSessions.remove(id)
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func refreshWorkspaceMutationReconciliationPrompt() {
        let id = ObjectIdentifier(shownSession)
        if let recovery = workspaceMutationRecoveryIDBySession[id].flatMap({ workspaceMutationRecoveries[$0] })
            ?? nextWorkspaceMutationRecovery()
        {
            let action: WorkspaceMutationRecoverySecondaryAction =
                if workspaceMutationRecoveryIDBySession[id] == recovery.id { .keepEditorCopy }
                else if !recovery.remainingSessions.isEmpty { .showEditorCopy }
                else { .stopTracking }
            workspaceMutationReconciliationPrompt = WorkspaceMutationReconciliationPrompt(
                recoveryID: recovery.id, operation: recovery.operation,
                sourceURL: recovery.sourceURL, secondaryAction: action
            )
            return
        }
        if let textRec = workspaceMutationTextRecoveryContexts[id], textRec.requiresExplicitStopTracking {
            workspaceMutationReconciliationPrompt = WorkspaceMutationReconciliationPrompt(
                recoveryID: textRec.recoveryID, operation: .textRecovery,
                sourceURL: textRec.originalURL, secondaryAction: .stopTracking
            )
            return
        }
        if !isActionableWorkspaceMutationTextRecoverySession(shownSession),
           let nextSession = nextWorkspaceMutationTextRecoverySession(),
           let textRec = workspaceMutationTextRecoveryContexts[ObjectIdentifier(nextSession)]
        {
            workspaceMutationReconciliationPrompt = WorkspaceMutationReconciliationPrompt(
                recoveryID: textRec.recoveryID, operation: .textRecovery,
                sourceURL: textRec.originalURL, secondaryAction: .showEditorCopy
            )
            return
        }
        workspaceMutationReconciliationPrompt = nil
    }

    func reconcileCurrentWorkspaceMutationRecovery() {
        guard let recoveryID = workspaceMutationRecoveryIDBySession[ObjectIdentifier(shownSession)]
            ?? workspaceMutationReconciliationPrompt?.recoveryID
            ?? nextWorkspaceMutationRecovery()?.id,
            let recovery = workspaceMutationRecoveries[recoveryID]
        else {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        if let pending = recovery.remainingSessions.first(where: { hasPendingEditorSource(for: $0) }) {
            present(
                AppStateError.pendingEditorSource(sessionStateURL(for: pending) ?? pending.fileURL ?? recovery.sourceURL),
                title: "Could Not Reconcile Workspace Item"
            )
            return
        }
        do { try beginWorkspaceNamespaceMutation(recovery.remainingSessions, allowingExistingRecovery: true) }
        catch { present(error, title: "Could Not Reconcile Workspace Item"); return }

        let completion: WorkspaceReconciliationResult
        do { completion = try reconcileWorkspaceMutationRecovery(id: recoveryID) }
        catch {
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

    func performWorkspaceMutationRecoverySecondaryAction() {
        guard let prompt = workspaceMutationReconciliationPrompt else {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        if prompt.operation == .textRecovery {
            guard let session = workspaceMutationTextRecoverySessions[prompt.recoveryID] else {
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
        guard let recovery = workspaceMutationRecoveries[prompt.recoveryID] else {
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
            do { try releaseWorkspaceMutationRecovery(id: recovery.id) }
            catch { present(error, title: "Could Not Stop Tracking Workspace Recovery"); return }
            drainWorkspaceMutationRefreshIfNeeded()
            promoteNextWorkspaceMutationRecoverySessionIfNeeded()
        }
    }

    func keepCurrentWorkspaceMutationEditorCopy() {
        let session = shownSession
        let id = ObjectIdentifier(session)
        guard workspaceMutationRecoveryIDBySession[id] != nil, let oldURL = sessionStateURL(for: session) else {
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
        guard workspaceMutationRecoveryIDBySession[ObjectIdentifier(shownSession)] == nil,
              !isActionableWorkspaceMutationTextRecoverySession(shownSession)
        else {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        if let recovery = nextWorkspaceMutationRecovery() {
            if let next = recovery.remainingSessions.first { showRecoverySession(next) }
            else { refreshWorkspaceMutationReconciliationPrompt() }
            return
        }
        if let next = nextWorkspaceMutationTextRecoverySession() {
            showRecoverySession(next)
            return
        }
        workspaceMutationReconciliationPrompt = nil
        restoreWorkspaceMutationTextRecoveryIfNeeded()
    }

    func nextWorkspaceMutationTextRecoverySession() -> DocumentSession? {
        workspaceMutationTextRecoverySessions.values
            .filter { $0 !== shownSession && workspaceMutationTextRecoveryContexts[ObjectIdentifier($0)] != nil && isActionableWorkspaceMutationTextRecoverySession($0) }
            .sorted {
                (workspaceMutationTextRecoveryContexts[ObjectIdentifier($0)]?.originalURL.absoluteString ?? "")
                    < (workspaceMutationTextRecoveryContexts[ObjectIdentifier($1)]?.originalURL.absoluteString ?? "")
            }
            .first
    }

    func isActionableWorkspaceMutationTextRecoverySession(_ session: DocumentSession) -> Bool {
        let id = ObjectIdentifier(session)
        guard let context = workspaceMutationTextRecoveryContexts[id], let stateURL = sessionStateURL(for: session) else {
            return false
        }
        if context.requiresExplicitStopTracking { return true }
        if detachedSessionURLs.contains(where: { exactFileURLSpellingMatches($0, stateURL) }) { return true }
        if case .some(.unavailable) = unanchoredManagedSessionOwnershipProofs[id] { return true }
        return false
    }

    func inspectReconciledWorkspaceSessions(_ sessions: [DocumentSession]) {
        for session in sessions { handleExternalChange(for: session, advancingDiskEvent: false) }
        restoreRecoveryPrompt(for: shownSession)
    }

    private func showRecoverySession(_ session: DocumentSession) {
        setCurrentDocument(session)
        reconcileSessionPolicyAfterEditorLeaseChange()
        restoreRecoveryPrompt(for: session)
    }
}
