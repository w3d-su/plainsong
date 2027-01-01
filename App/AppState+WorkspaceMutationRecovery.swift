import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    var workspaceMutationRecoveryBannerPlacement: WorkspaceMutationRecoveryBannerPlacement {
        // The load-failure fence is app-global. The banner has one home window (§3.2).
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
        guard hasWorkspaceMutationRecoveryLoadFailure else {
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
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

    /// A terminal proof helper may install its freshly resolved recovery context even on the
    /// ordinary success path. Durable journal removal and runtime release are one logical
    /// transition; leaving that installed value behind would permanently fence quit and every
    /// later namespace mutation despite the filesystem transaction having completed.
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
}
