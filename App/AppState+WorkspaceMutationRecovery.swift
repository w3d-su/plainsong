import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    struct RecoveryAuthorityTarget {
        let session: DocumentSession, location: FSLocation, identity: WorkspaceFileSystemIdentity
    }

    var workspaceMutationRecoveryBannerPlacement: WorkspaceMutationRecoveryBannerPlacement {
        guard KeyWindowRouter.shared.isHome(self) else { return .hidden }
        if hasWorkspaceMutationRecoveryLoadFailure { return .global }
        return registry.workspaceMutationReconciliationPrompt == nil ? .hidden : (hasOpenDocument ? .editor : .global)
    }

    var hasWorkspaceMutationRecoveryLoadFailure: Bool {
        registry.opRecoveryLoadFailed || registry.textRecoveryLoadFailed
    }

    var mutationRecoveryLoadFailureMessage: String {
        let prefix = switch (registry.opRecoveryLoadFailed, registry.textRecoveryLoadFailed) {
        case (true, true): "Workspace operation and editor-text recovery"
        case (true, false): "Workspace operation recovery"
        case (false, true): "Editor-text recovery"
        case (false, false): ""
        }
        guard !prefix.isEmpty else { return "Workspace recovery is available." }
        return "\(prefix) could not be loaded. "
            + "File access is paused until the unreadable recovery is preserved separately."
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
        let textHadFailed = registry.textRecoveryLoadFailed; let hadPendingOps = !registry.pendingOpRecoveryRecords
            .isEmpty
        do {
            if registry.opRecoveryLoadFailed {
                try registry.opRecoveryStore.quarantineAfterLoadFailure()
                registry.opRecoveryLoadFailed = false; registry.opRecoveryLoadError = nil
            }
            if registry.textRecoveryLoadFailed {
                try registry.textRecoveryStore.quarantineAfterLoadFailure()
                registry.textRecoveryLoadFailed = false; registry.textRecoveryLoadError = nil
            }
            refreshWorkspaceMutationRecoveryLoadErrors(); restoreWorkspaceMutationOperationRecoveryIfNeeded()
            if textHadFailed, !hadPendingOps {
                mergeAndPromoteBundledWorkspaceMutationTextRecoveryRecords(
                    from: registry.opRecoveryRecords.values.sorted {
                        $0.updatedAt != $1.updatedAt ? $0.updatedAt < $1.updatedAt : $0.id.uuidString < $1.id.uuidString
                    }
                )
            }
            restoreWorkspaceMutationTextRecoveryIfNeeded()
            if windowState.presentedError?
                .title == "Could Not Load Workspace Recovery" { windowState.presentedError = nil }
            refreshWorkspaceMutationReconciliationPrompt()
        } catch {
            refreshWorkspaceMutationRecoveryLoadErrors()
            present(error, title: "Could Not Stop Tracking Workspace Recovery")
        }
    }

    func refreshWorkspaceMutationRecoveryLoadErrors() {
        registry.recoveryLoadErrors = [registry.opRecoveryLoadError, registry.textRecoveryLoadError].compactMap(\.self)
    }

    func workspaceMutationRetainedRecoverySessions() -> [DocumentSession] {
        registry
            .sessions(from: [.mutationRecovery])
    }

    func nextWorkspaceMutationRecovery() -> WorkspaceMutationRecoveryContext? {
        registry.mutationRecoveries.values.sorted {
            $0.sourceURL.absoluteString == $1.sourceURL.absoluteString
                ? $0.id.uuidString < $1.id.uuidString
                : $0.sourceURL.absoluteString < $1.sourceURL.absoluteString
        }.first
    }

    func releaseWorkspaceMutationRecoverySession(_ session: DocumentSession) throws {
        let id = ObjectIdentifier(session)
        guard let recoveryID = registry[id].mutationRecoveryID else {
            registry.setIndeterminateMutation(false, for: id); return
        }
        guard let recovery = registry.mutationRecoveries[recoveryID] else { return }
        let updated: WorkspaceMutationRecoveryContext
        switch recovery {
        case .creation, .unavailable: return
        case var .relocation(ctx): ctx.remainingSessionIDs.remove(id); updated = .relocation(ctx)
        case var .trash(ctx): ctx.remainingSessionIDs.remove(id); updated = .trash(ctx)
        }
        try persistWorkspaceMutationRecoveryUpdate(updated)
        registry[id].mutationRecoveryID = nil; registry.setIndeterminateMutation(false, for: id)
    }

    func isWorkspaceMutationRecoveryCandidate(_ location: FSLocation, excludingRecoveryID: UUID? = nil) -> Bool {
        isWorkspaceMutationRecoveryCandidate(fileURL: location.fileURL, excludingRecoveryID: excludingRecoveryID)
    }

    func isWorkspaceMutationRecoveryCandidate(fileURL: URL, excludingRecoveryID: UUID? = nil) -> Bool {
        registry.mutationRecoveries.values.contains { recovery in
            guard recovery.id != excludingRecoveryID else { return false }
            if case .unavailable = recovery { return true }
            return recovery.retainedCandidateLocations.contains { candidate in
                guard let rel = try? candidate.rootAuthority.relativePath(forFileURL: fileURL) else { return false }
                let caseSensitive = (try? WorkspaceNoFollowItemInspector.parentIsCaseSensitive(of: candidate))
                    ?? (try? WorkspaceNoFollowItemInspector.rootIsCaseSensitive(of: candidate)) ?? false
                let key = workspaceSaveCopyAliasKey(rel, parentIsCaseSensitive: caseSensitive)
                return workspaceMutationDestination(
                    key,
                    owns: candidate.relativePath,
                    parentIsCaseSensitive: caseSensitive
                )
            }
        }
    }

    func quarantineWorkspaceMutationSessions(recoveryID: UUID, sessions: [DocumentSession]) {
        for session in sessions {
            let id = ObjectIdentifier(session)
            registry[id].mutationRecoveryID = recoveryID; registry.setIndeterminateMutation(true, for: id)
            cancelAutosave(for: session); registry.cancelExternalDiskInspectionTask(for: id)
            supersedeExternalResolutionRead(for: session); discardEditorImageAssetDocumentAuthority(for: session)
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func reconcileWorkspaceMutationRecovery(id recoveryID: UUID) throws -> WorkspaceReconciliationResult {
        guard let recovery = registry.mutationRecoveries[recoveryID] else {
            throw MutErr.indeterminateOperation(URL(fileURLWithPath: "/"), .namespaceChanged)
        }
        switch recovery {
        case let .creation(ctx): return try reconcileWorkspaceCreation(ctx)
        case let .relocation(ctx): return try reconcileWorkspaceRelocation(ctx)
        case let .trash(ctx): return try reconcileWorkspaceTrash(ctx)
        case let .unavailable(ctx):
            registry.mutationRecoveries[recoveryID] = try restoreWorkspaceMutationOperationRecovery(ctx.record)
            return try reconcileWorkspaceMutationRecovery(id: recoveryID)
        }
    }

    func releaseWorkspaceMutationRecovery(
        id recoveryID: UUID, knownRecovery: WorkspaceMutationRecoveryContext? = nil
    ) throws {
        guard let recovery = registry.mutationRecoveries[recoveryID] ?? knownRecovery else { return }
        do {
            try ensureWorkspaceMutationRecoveryTextIsDurable(recovery)
            try removePersistedWorkspaceMutationRecovery(id: recoveryID)
        } catch {
            do { try persistAndInstallWorkspaceMutationRecovery(recovery) } catch {
                registry.mutationRecoveries[recoveryID] = recovery
            }
            refreshWorkspaceMutationReconciliationPrompt(); throw error
        }
        clearInstalledWorkspaceMutationRecovery(id: recoveryID, knownRecovery: recovery)
    }

    func clearInstalledWorkspaceMutationRecovery(
        id recoveryID: UUID, knownRecovery: WorkspaceMutationRecoveryContext? = nil
    ) {
        let recovery = registry.mutationRecoveries[recoveryID] ?? knownRecovery
        registry.mutationRecoveries[recoveryID] = nil
        for id in recovery?.remainingSessionIDs ?? [] {
            if registry[id].mutationRecoveryID == recoveryID { registry[id].mutationRecoveryID = nil }
            registry.setIndeterminateMutation(false, for: id)
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func refreshWorkspaceMutationReconciliationPrompt() {
        let rec = registry[shownSession]
        if let recovery = rec.mutationRecoveryID.flatMap({ registry.mutationRecoveries[$0] })
            ?? nextWorkspaceMutationRecovery()
        {
            let action: WorkspaceMutationRecoverySecondaryAction = rec.mutationRecoveryID == recovery.id
                ? .keepEditorCopy : (!recovery.remainingSessions.isEmpty ? .showEditorCopy : .stopTracking)
            registry.workspaceMutationReconciliationPrompt = .init(
                recoveryID: recovery.id, operation: recovery.operation,
                sourceURL: recovery.sourceURL, secondaryAction: action
            )
        } else if let textRec = rec.textRecoveryContext, textRec.requiresExplicitStopTracking {
            registry.workspaceMutationReconciliationPrompt = .init(
                recoveryID: textRec.recoveryID, operation: .textRecovery,
                sourceURL: textRec.originalURL, secondaryAction: .stopTracking
            )
        } else if !isActionableWorkspaceMutationTextRecoverySession(shownSession),
                  let next = nextWorkspaceMutationTextRecoverySession(),
                  let textRec = registry[next].textRecoveryContext
        {
            registry.workspaceMutationReconciliationPrompt = .init(
                recoveryID: textRec.recoveryID, operation: .textRecovery,
                sourceURL: textRec.originalURL, secondaryAction: .showEditorCopy
            )
        } else { registry.workspaceMutationReconciliationPrompt = nil }
    }

    func reconcileCurrentWorkspaceMutationRecovery() {
        guard let recoveryID = registry[shownSession].mutationRecoveryID
            ?? registry.workspaceMutationReconciliationPrompt?.recoveryID ?? nextWorkspaceMutationRecovery()?.id,
            let recovery = registry.mutationRecoveries[recoveryID]
        else { refreshWorkspaceMutationReconciliationPrompt(); return }
        if let pending = recovery.remainingSessions.first(where: { hasPendingEditorSource(for: $0) }) {
            let url = sessionStateURL(for: pending) ?? pending.fileURL ?? recovery.sourceURL
            present(AppStateError.pendingEditorSource(url), title: "Could Not Reconcile Workspace Item"); return
        }
        let completion: WorkspaceReconciliationResult
        do {
            completion = try withWorkspaceNamespaceMutation(
                recovery.remainingSessions, allowingExistingRecovery: true
            ) { try reconcileWorkspaceMutationRecovery(id: recoveryID) }
        } catch {
            present(error, title: "Could Not Reconcile Workspace Item")
            refreshWorkspaceMutationReconciliationPrompt(); return
        }
        switch completion {
        case .creation: break
        case let .relocation(records):
            resumeWorkspaceRelocationWork(records); inspectReconciledWorkspaceSessions(records.map(\.session))
        case let .trashRestored(records):
            resumeWorkspaceTrashWork(records); inspectReconciledWorkspaceSessions(records.map(\.session))
        case let .trashFinished(records): resumeWorkspaceTrashWork(records)
        }
        promoteNextWorkspaceMutationRecoverySessionIfNeeded()
    }

    func performWorkspaceMutationRecoverySecondaryAction() {
        guard let prompt = registry.workspaceMutationReconciliationPrompt else {
            refreshWorkspaceMutationReconciliationPrompt(); return
        }
        if prompt.operation == .textRecovery { performTextRecoverySecondaryAction(prompt); return }
        guard let recovery = registry.mutationRecoveries[prompt.recoveryID] else {
            refreshWorkspaceMutationReconciliationPrompt(); return
        }
        switch prompt.secondaryAction {
        case .keepEditorCopy: keepCurrentWorkspaceMutationEditorCopy()
        case .showEditorCopy:
            if let session = recovery.remainingSessions.first { showRecoverySession(session) } else {
                refreshWorkspaceMutationReconciliationPrompt()
            }
        case .stopTracking:
            guard recovery.remainingSessions.isEmpty else { refreshWorkspaceMutationReconciliationPrompt(); return }
            guard presentError(title: "Could Not Stop Tracking Workspace Recovery", {
                try releaseWorkspaceMutationRecovery(id: recovery.id)
            }) else { return }
            drainWorkspaceMutationRefreshIfNeeded(); promoteNextWorkspaceMutationRecoverySessionIfNeeded()
        }
    }

    private func performTextRecoverySecondaryAction(_ prompt: WorkspaceMutationReconciliationPrompt) {
        guard let session = registry.textRecoverySessions[prompt.recoveryID] else {
            refreshWorkspaceMutationReconciliationPrompt(); return
        }
        if prompt.secondaryAction == .stopTracking { stopTrackingWorkspaceMutationTextRecovery(for: session) } else {
            showRecoverySession(session)
        }
    }

    func keepCurrentWorkspaceMutationEditorCopy() {
        let session = shownSession
        guard registry[session].mutationRecoveryID != nil, let oldURL = sessionStateURL(for: session) else {
            refreshWorkspaceMutationReconciliationPrompt(); return
        }
        guard presentError(title: "Could Not Preserve Recovery Copy", {
            try persistWorkspaceMutationTextRecovery(for: session)
            try releaseWorkspaceMutationRecoverySession(session)
        }) else { return }
        discardEditorImageAssetDocumentAuthority(for: session); markSessionDetachedFromMissingFile(session, url: oldURL)
        refreshWorkspaceMutationReconciliationPrompt(); restoreRecoveryPrompt(for: session)
    }

    func promoteNextWorkspaceMutationRecoverySessionIfNeeded() {
        guard registry[shownSession].mutationRecoveryID == nil,
              !isActionableWorkspaceMutationTextRecoverySession(shownSession)
        else { refreshWorkspaceMutationReconciliationPrompt(); return }
        if let recovery = nextWorkspaceMutationRecovery() {
            if let next = recovery.remainingSessions.first { showRecoverySession(next) } else {
                refreshWorkspaceMutationReconciliationPrompt()
            }
            return
        }
        if let next = nextWorkspaceMutationTextRecoverySession() { showRecoverySession(next); return }
        registry.workspaceMutationReconciliationPrompt = nil; restoreWorkspaceMutationTextRecoveryIfNeeded()
    }

    func nextWorkspaceMutationTextRecoverySession() -> DocumentSession? {
        registry.textRecoverySessions.values
            .filter {
                $0 !== shownSession && registry[$0]
                    .textRecoveryContext != nil && isActionableWorkspaceMutationTextRecoverySession($0)
            }
            .sorted {
                (registry[$0].textRecoveryContext?.originalURL.absoluteString ?? "")
                    < (registry[$1].textRecoveryContext?.originalURL.absoluteString ?? "")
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
        setCurrentDocument(session); reconcileSessionPolicyAfterEditorLeaseChange(); restoreRecoveryPrompt(for: session)
    }
}
