import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor extension AppState {
    struct RecoveryAuthorityTarget { let session: DocumentSession, location: FSLocation, identity: WSFileID }

    var workspaceMutationRecoveryBannerPlacement: WorkspaceMutationRecoveryBannerPlacement {
        guard KeyWindowRouter.shared.isHome(self) else { return .hidden }
        if hasWorkspaceMutationRecoveryLoadFailure { return .global }
        return registry.workspaceMutationReconciliationPrompt == nil ? .hidden : (hasOpenDocument ? .editor : .global)
    }

    var hasWorkspaceMutationRecoveryLoadFailure: Bool {
        registry.workspaceMutationOperationRecoveryLoadFailed || registry.workspaceMutationTextRecoveryLoadFailed
    }

    func validateWorkspaceMutationRecoveryStoresLoaded(at url: URL? = nil) throws {
        guard !hasWorkspaceMutationRecoveryLoadFailure else {
            let fallback = url ?? workspaceRootURL ?? sessionStateURL(for: shownSession)
                ?? shownSession.fileURL ?? URL(fileURLWithPath: "/")
            throw AppStateError.workspaceMutationRecoveryUnavailable(fallback)
        }
    }

    func stopTrackingWorkspaceMutationRecoveryLoadFailure() {
        let reg = registry
        guard hasWorkspaceMutationRecoveryLoadFailure else { refreshWorkspaceMutationReconciliationPrompt(); return }
        let textHadFailed = reg.workspaceMutationTextRecoveryLoadFailed
        let hadPendingOps = !reg.pendingWorkspaceMutationOperationRecoveryRecords.isEmpty
        let syncErrs = {
            reg.workspaceMutationRecoveryLoadErrors = [
                reg.workspaceMutationOperationRecoveryLoadError, reg.workspaceMutationTextRecoveryLoadError,
            ].compactMap(\.self)
        }
        do {
            if reg.workspaceMutationOperationRecoveryLoadFailed {
                try reg.workspaceMutationOperationRecoveryStore.quarantineAfterLoadFailure()
                reg.workspaceMutationOperationRecoveryLoadFailed = false
                reg.workspaceMutationOperationRecoveryLoadError = nil
            }
            if reg.workspaceMutationTextRecoveryLoadFailed {
                try reg.workspaceMutationTextRecoveryStore.quarantineAfterLoadFailure()
                reg.workspaceMutationTextRecoveryLoadFailed = false; reg.workspaceMutationTextRecoveryLoadError = nil
            }
            syncErrs(); restoreWorkspaceMutationOperationRecoveryIfNeeded()
            if textHadFailed, !hadPendingOps {
                mergeAndPromoteBundledWorkspaceMutationTextRecoveryRecords(
                    from: sortRecoveryRecords(Array(reg.workspaceMutationOperationRecoveryRecords.values))
                )
            }
            restoreWorkspaceMutationTextRecoveryIfNeeded()
            if windowState.presentedError?.title == "Could Not Load Workspace Recovery" {
                windowState.presentedError = nil
            }
            refreshWorkspaceMutationReconciliationPrompt()
        } catch {
            syncErrs(); present(error, title: "Could Not Stop Tracking Workspace Recovery")
        }
    }

    func nextWorkspaceMutationRecovery() -> WorkspaceMutationRecoveryContext? {
        registry.workspaceMutationRecoveries.values.min {
            $0.sourceURL.absoluteString == $1.sourceURL.absoluteString
                ? $0.id.uuidString < $1.id.uuidString : $0.sourceURL.absoluteString < $1.sourceURL.absoluteString
        }
    }

    func isWorkspaceMutationRecoveryCandidate(_ location: FSLocation, excludingRecoveryID: UUID? = nil) -> Bool {
        isWorkspaceMutationRecoveryCandidate(fileURL: location.fileURL, excludingRecoveryID: excludingRecoveryID)
    }

    func isWorkspaceMutationRecoveryCandidate(fileURL: URL, excludingRecoveryID: UUID? = nil) -> Bool {
        registry.workspaceMutationRecoveries.values.contains { recovery in
            guard recovery.id != excludingRecoveryID else { return false }
            if case .unavailable = recovery { return true }
            return recovery.retainedCandidateLocations.contains { cand in
                guard let rel = try? cand.rootAuthority.relativePath(forFileURL: fileURL) else { return false }
                let cs = (try? WorkspaceNoFollowItemInspector.parentIsCaseSensitive(of: cand))
                    ?? (try? WorkspaceNoFollowItemInspector.rootIsCaseSensitive(of: cand)) ?? false
                let key = workspaceSaveCopyAliasKey(rel, parentIsCaseSensitive: cs)
                return workspaceMutationDestination(key, owns: cand.relativePath, parentIsCaseSensitive: cs)
            }
        }
    }

    func quarantineWorkspaceMutationSessions(recoveryID: UUID, sessions: [DocumentSession]) {
        let reg = registry
        for session in sessions {
            let id = ObjectIdentifier(session)
            reg[id].mutationRecoveryID = recoveryID; reg.set(\.hasIndeterminateMutation, true, for: id)
            cancelAutosave(for: session); reg.cancelExternalDiskInspectionTask(for: id)
            supersedeExternalResolutionRead(for: session); discardEditorImageAssetDocumentAuthority(for: session)
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func reconcileWorkspaceMutationRecovery(id recoveryID: UUID) throws -> WorkspaceReconciliationResult {
        guard let recovery = registry.workspaceMutationRecoveries[recoveryID] else {
            throw MutErr.indeterminateOperation(URL(fileURLWithPath: "/"), .namespaceChanged)
        }
        switch recovery {
        case let .creation(ctx): return try reconcileWorkspaceCreation(ctx)
        case let .relocation(ctx): return try reconcileWorkspaceRelocation(ctx)
        case let .trash(ctx): return try reconcileWorkspaceTrash(ctx)
        case let .unavailable(rec, _):
            registry.workspaceMutationRecoveries[recoveryID] = try restoreWorkspaceMutationOperationRecovery(rec)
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
            do { try persistWorkspaceMutationRecoveryUpdate(recovery) } catch {
                registry.workspaceMutationRecoveries[recoveryID] = recovery
            }
            refreshWorkspaceMutationReconciliationPrompt(); throw error
        }
        clearInstalledWorkspaceMutationRecovery(id: recoveryID, knownRecovery: recovery)
    }

    func clearInstalledWorkspaceMutationRecovery(
        id recoveryID: UUID, knownRecovery: WorkspaceMutationRecoveryContext? = nil
    ) {
        let reg = registry, recovery = reg.workspaceMutationRecoveries[recoveryID] ?? knownRecovery
        reg.workspaceMutationRecoveries[recoveryID] = nil
        for id in recovery?.remainingSessionIDs ?? [] {
            if reg[id].mutationRecoveryID == recoveryID { reg[id].mutationRecoveryID = nil }
            reg.set(\.hasIndeterminateMutation, false, for: id)
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func refreshWorkspaceMutationReconciliationPrompt() {
        let reg = registry, rec = reg[shownSession]
        if let recovery = rec.mutationRecoveryID
            .flatMap({ reg.workspaceMutationRecoveries[$0] }) ?? nextWorkspaceMutationRecovery()
        {
            let act: WorkspaceMutationRecoverySecondaryAction = rec.mutationRecoveryID == recovery.id
                ? .keepEditorCopy : (!recovery.remainingSessions.isEmpty ? .showEditorCopy : .stopTracking)
            reg.workspaceMutationReconciliationPrompt = .init(recoveryID: recovery.id,
                                                              operation: recovery.operation,
                                                              sourceURL: recovery.sourceURL, secondaryAction: act)
        } else if let textRec = rec.textRecoveryContext, textRec.requiresExplicitStopTracking {
            reg.workspaceMutationReconciliationPrompt = .init(
                recoveryID: textRec.recoveryID, operation: .textRecovery,
                sourceURL: textRec.originalURL, secondaryAction: .stopTracking
            )
        } else if !isActionableWorkspaceMutationTextRecoverySession(shownSession),
                  let next = nextWorkspaceMutationTextRecoverySession(), let textRec = reg[next].textRecoveryContext
        {
            reg.workspaceMutationReconciliationPrompt = .init(
                recoveryID: textRec.recoveryID, operation: .textRecovery,
                sourceURL: textRec.originalURL, secondaryAction: .showEditorCopy
            )
        } else { reg.workspaceMutationReconciliationPrompt = nil }
    }

    func reconcileCurrentWorkspaceMutationRecovery() {
        let reg = registry
        guard let recoveryID = reg[shownSession].mutationRecoveryID
            ?? reg.workspaceMutationReconciliationPrompt?.recoveryID ?? nextWorkspaceMutationRecovery()?.id,
            let recovery = reg.workspaceMutationRecoveries[recoveryID]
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
        case let .relocation(recs):
            resumeWorkspaceRelocationWork(recs)
            recs.forEach { handleExternalChange(for: $0.session, advancingDiskEvent: false) }
            restoreRecoveryPrompt(for: shownSession)
        case let .trashRestored(recs):
            resumeWorkspaceTrashWork(recs)
            recs.forEach { handleExternalChange(for: $0.session, advancingDiskEvent: false) }
            restoreRecoveryPrompt(for: shownSession)
        case let .trashFinished(recs): resumeWorkspaceTrashWork(recs)
        }
        promoteNextWorkspaceMutationRecoverySessionIfNeeded()
    }

    // swiftlint:disable:next cyclomatic_complexity
    func performWorkspaceMutationRecoverySecondaryAction() {
        let reg = registry
        guard let prompt = reg.workspaceMutationReconciliationPrompt else {
            refreshWorkspaceMutationReconciliationPrompt(); return
        }
        if prompt.operation == .textRecovery {
            guard let ses = reg.workspaceMutationTextRecoverySessions[prompt.recoveryID] else {
                refreshWorkspaceMutationReconciliationPrompt(); return
            }
            if prompt.secondaryAction == .stopTracking {
                stopTrackingWorkspaceMutationTextRecovery(for: ses)
            } else { showRecoverySession(ses) }
            return
        }
        guard let recovery = reg.workspaceMutationRecoveries[prompt.recoveryID] else {
            refreshWorkspaceMutationReconciliationPrompt(); return
        }
        switch prompt.secondaryAction {
        case .keepEditorCopy: keepCurrentWorkspaceMutationEditorCopy()
        case .showEditorCopy:
            if let ses = recovery.remainingSessions.first {
                showRecoverySession(ses)
            } else { refreshWorkspaceMutationReconciliationPrompt() }
        case .stopTracking:
            guard recovery.remainingSessions.isEmpty else { refreshWorkspaceMutationReconciliationPrompt(); return }
            guard presentError(title: "Could Not Stop Tracking Workspace Recovery", {
                try releaseWorkspaceMutationRecovery(id: recovery.id)
            }) else { return }
            drainWorkspaceMutationRefreshIfNeeded(); promoteNextWorkspaceMutationRecoverySessionIfNeeded()
        }
    }

    func keepCurrentWorkspaceMutationEditorCopy() {
        let session = shownSession, id = ObjectIdentifier(session), reg = registry
        guard let recoveryID = reg[id].mutationRecoveryID, let oldURL = sessionStateURL(for: session) else {
            refreshWorkspaceMutationReconciliationPrompt(); return
        }
        guard presentError(title: "Could Not Preserve Recovery Copy", {
            try persistWorkspaceMutationTextRecovery(for: session)
            if let recovery = reg.workspaceMutationRecoveries[recoveryID] {
                let updated: WorkspaceMutationRecoveryContext? = switch recovery {
                case .creation, .unavailable: nil
                case var .relocation(ctx): { ctx.remainingSessionIDs.remove(id); return .relocation(ctx) }()
                case var .trash(ctx): { ctx.remainingSessionIDs.remove(id); return .trash(ctx) }()
                }
                if let updated {
                    try persistWorkspaceMutationRecoveryUpdate(updated)
                    reg[id].mutationRecoveryID = nil; reg.set(\.hasIndeterminateMutation, false, for: id)
                }
            }
        }) else { return }
        discardEditorImageAssetDocumentAuthority(for: session); markSessionDetachedFromMissingFile(session, url: oldURL)
        refreshWorkspaceMutationReconciliationPrompt(); restoreRecoveryPrompt(for: session)
    }

    func promoteNextWorkspaceMutationRecoverySessionIfNeeded() {
        guard registry[shownSession].mutationRecoveryID == nil,
              !isActionableWorkspaceMutationTextRecoverySession(shownSession)
        else { refreshWorkspaceMutationReconciliationPrompt(); return }
        if let recovery = nextWorkspaceMutationRecovery() {
            if let next = recovery.remainingSessions.first {
                showRecoverySession(next)
            } else { refreshWorkspaceMutationReconciliationPrompt() }
            return
        }
        if let next = nextWorkspaceMutationTextRecoverySession() { showRecoverySession(next); return }
        registry.workspaceMutationReconciliationPrompt = nil; restoreWorkspaceMutationTextRecoveryIfNeeded()
    }

    func nextWorkspaceMutationTextRecoverySession() -> DocumentSession? {
        registry.workspaceMutationTextRecoverySessions.values.filter {
            $0 !== shownSession && registry[$0].textRecoveryContext != nil
                && isActionableWorkspaceMutationTextRecoverySession($0)
        }.min {
            (registry[$0].textRecoveryContext?.originalURL.absoluteString ?? "")
                < (registry[$1].textRecoveryContext?.originalURL.absoluteString ?? "")
        }
    }

    private func showRecoverySession(_ session: DocumentSession) {
        setCurrentDocument(session); reconcileSessionPolicyAfterEditorLeaseChange(); restoreRecoveryPrompt(for: session)
    }
}
