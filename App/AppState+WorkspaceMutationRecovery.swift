import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func captureWorkspaceMutationParentAuthority(
        for location: WorkspaceFileSystemLocation,
        expecting parentExpectation: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceMutationBookmarkAuthority {
        try SecurityScopedAccess.withAccess(to: location.securityScopedURL) {
            let standalone = try WorkspaceFileSystemLocation(fileURL: location.fileURL)
            return try captureWorkspaceMutationBookmarkAuthority(
                at: standalone.rootAuthority.canonicalRootURL,
                destinationLeafName: standalone.relativePath,
                expectingParent: parentExpectation
            )
        }
    }

    func workspaceMutationRetainedRecoverySessions() -> [DocumentSession] {
        registry.sessions(from: [.mutationRecovery])
    }

    func nextWorkspaceMutationRecovery() -> WorkspaceMutationRecoveryContext? {
        workspaceMutationRecoveries.values.sorted {
            if $0.sourceURL.absoluteString == $1.sourceURL.absoluteString {
                return $0.id.uuidString < $1.id.uuidString
            }
            return $0.sourceURL.absoluteString < $1.sourceURL.absoluteString
        }.first
    }

    func releaseWorkspaceMutationRecoverySession(_ session: DocumentSession) throws {
        let sessionIdentity = ObjectIdentifier(session)
        guard let recoveryID = workspaceMutationRecoveryIDBySession[sessionIdentity] else {
            indeterminateWorkspaceMutationSessions.remove(sessionIdentity)
            return
        }

        guard let recovery = workspaceMutationRecoveries[recoveryID] else { return }
        let updatedRecovery: WorkspaceMutationRecoveryContext
        switch recovery {
        case .creation:
            return
        case var .relocation(context):
            context.remainingSessionIDs.remove(sessionIdentity)
            updatedRecovery = .relocation(context)
        case var .trash(context):
            context.remainingSessionIDs.remove(sessionIdentity)
            updatedRecovery = .trash(context)
        case .unavailable:
            return
        }
        try persistWorkspaceMutationRecoveryUpdate(updatedRecovery)
        workspaceMutationRecoveryIDBySession[sessionIdentity] = nil
        indeterminateWorkspaceMutationSessions.remove(sessionIdentity)
    }

    func isWorkspaceMutationRecoveryCandidate(
        _ location: WorkspaceFileSystemLocation,
        excludingRecoveryID: UUID? = nil
    ) -> Bool {
        isWorkspaceMutationRecoveryCandidate(
            fileURL: location.fileURL,
            excludingRecoveryID: excludingRecoveryID
        )
    }

    /// The same check for a destination known only by its file URL (one-shot export's
    /// leaf-path inspection has no root authority).
    func isWorkspaceMutationRecoveryCandidate(
        fileURL: URL,
        excludingRecoveryID: UUID? = nil
    ) -> Bool {
        workspaceMutationRecoveries.values.contains { recovery in
            guard recovery.id != excludingRecoveryID else { return false }
            if case .unavailable = recovery {
                return true
            }
            return recovery.retainedCandidateLocations.contains { candidate in
                guard let candidateRelativePath = try?
                    candidate.rootAuthority.relativePath(
                        forFileURL: fileURL
                    )
                else {
                    return false
                }
                let parentIsCaseSensitive =
                    (try? WorkspaceNoFollowItemInspector.parentIsCaseSensitive(
                        of: candidate
                    )) ??
                    (try? WorkspaceNoFollowItemInspector.rootIsCaseSensitive(
                        of: candidate
                    )) ?? false
                let requestedKey = workspaceSaveCopyAliasKey(
                    candidateRelativePath,
                    parentIsCaseSensitive: parentIsCaseSensitive
                )
                return workspaceMutationDestination(
                    requestedKey,
                    owns: candidate.relativePath,
                    parentIsCaseSensitive: parentIsCaseSensitive
                )
            }
        }
    }

    func quarantineWorkspaceMutationSessions(
        recoveryID: UUID,
        sessions: [DocumentSession]
    ) {
        for session in sessions {
            let sessionIdentity = ObjectIdentifier(session)
            workspaceMutationRecoveryIDBySession[sessionIdentity] = recoveryID
            indeterminateWorkspaceMutationSessions.insert(sessionIdentity)
            cancelAutosave(for: session)
            externalDiskInspectionTasks.removeValue(forKey: sessionIdentity)?.task.cancel()
            supersedeExternalResolutionRead(for: session)
            discardEditorImageAssetDocumentAuthority(for: session)
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func reconcileWorkspaceMutationRecovery(
        id recoveryID: UUID
    ) throws -> WorkspaceReconciliationResult {
        guard let recovery = workspaceMutationRecoveries[recoveryID] else {
            throw WorkspaceMutationError.indeterminateOperation(
                URL(fileURLWithPath: "/"),
                .namespaceChanged
            )
        }
        switch recovery {
        case let .creation(context):
            return try reconcileWorkspaceCreation(context)
        case let .relocation(context):
            return try reconcileWorkspaceRelocation(context)
        case let .trash(context):
            return try reconcileWorkspaceTrash(context)
        case let .unavailable(context):
            let restored = try restoreWorkspaceMutationOperationRecovery(
                context.record
            )
            workspaceMutationRecoveries[recoveryID] = restored
            return try reconcileWorkspaceMutationRecovery(id: recoveryID)
        }
    }

    func releaseWorkspaceMutationRecovery(
        id recoveryID: UUID,
        knownRecovery: WorkspaceMutationRecoveryContext? = nil
    ) throws {
        guard let recovery = workspaceMutationRecoveries[recoveryID] ?? knownRecovery else {
            return
        }
        do {
            try ensureWorkspaceMutationRecoveryTextIsDurable(recovery)
            try removePersistedWorkspaceMutationRecovery(id: recoveryID)
        } catch {
            let removalError = error
            do {
                try persistAndInstallWorkspaceMutationRecovery(recovery)
            } catch {
                workspaceMutationRecoveries[recoveryID] = recovery
            }
            refreshWorkspaceMutationReconciliationPrompt()
            throw removalError
        }
        clearInstalledWorkspaceMutationRecovery(
            id: recoveryID,
            knownRecovery: recovery
        )
    }

    /// A terminal proof helper may install its freshly resolved recovery context even on the
    /// ordinary success path. Durable journal removal and runtime release are one logical
    /// transition; leaving that installed value behind would permanently fence quit and every
    /// later namespace mutation despite the filesystem transaction having completed.
    func clearInstalledWorkspaceMutationRecovery(
        id recoveryID: UUID,
        knownRecovery: WorkspaceMutationRecoveryContext? = nil
    ) {
        let recovery = workspaceMutationRecoveries[recoveryID] ?? knownRecovery
        workspaceMutationRecoveries[recoveryID] = nil
        for sessionIdentity in recovery?.remainingSessionIDs ?? [] {
            if workspaceMutationRecoveryIDBySession[sessionIdentity] == recoveryID {
                workspaceMutationRecoveryIDBySession[sessionIdentity] = nil
            }
            indeterminateWorkspaceMutationSessions.remove(sessionIdentity)
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func nextWorkspaceMutationTextRecoverySession() -> DocumentSession? {
        workspaceMutationTextRecoverySessions.values
            .filter { session in
                guard !registry.isShownByAnyWindow(session),
                      workspaceMutationTextRecoveryContexts[ObjectIdentifier(session)] != nil
                else { return false }
                return isActionableWorkspaceMutationTextRecoverySession(session)
            }
            .sorted {
                let firstURL = workspaceMutationTextRecoveryContexts[ObjectIdentifier($0)]?
                    .originalURL.absoluteString ?? ""
                let secondURL = workspaceMutationTextRecoveryContexts[ObjectIdentifier($1)]?
                    .originalURL.absoluteString ?? ""
                return firstURL < secondURL
            }
            .first
    }

    func isActionableWorkspaceMutationTextRecoverySession(
        _ session: DocumentSession
    ) -> Bool {
        let sessionIdentity = ObjectIdentifier(session)
        guard let context = workspaceMutationTextRecoveryContexts[sessionIdentity],
              let stateURL = sessionStateURL(for: session)
        else {
            return false
        }
        if context.requiresExplicitStopTracking {
            return true
        }
        if detachedSessionURLs.contains(where: {
            exactFileURLSpellingMatches($0, stateURL)
        }) {
            return true
        }
        if case .some(.unavailable) =
            unanchoredManagedSessionOwnershipProofs[sessionIdentity]
        {
            return true
        }
        return false
    }

    func inspectReconciledWorkspaceSessions(_ sessions: [DocumentSession]) {
        for session in sessions {
            handleExternalChange(for: session, advancingDiskEvent: false)
        }
        restoreRecoveryPrompt(for: shownSession)
    }
}
