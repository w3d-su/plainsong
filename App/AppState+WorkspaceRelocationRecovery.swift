import Foundation
import WorkspaceKit

@MainActor
extension AppState {
    func installWorkspaceRelocationRecovery(
        plan: WorkspaceRelocationPlan,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation,
        reason: WorkspaceItemMutationFailure,
        actualMovedExpectation: WorkspaceItemMutationExpectation? = nil
    ) {
        let sourceParentAuthority = try? captureWorkspaceMutationParentAuthority(
            for: plan.source, expecting: sourceParentExpectation
        )
        let destinationParentAuthority = try? captureWorkspaceMutationParentAuthority(
            for: plan.destination, expecting: destinationParentExpectation
        )
        let relocatedItemAuthority =
            (try? captureWorkspaceMutationItemBookmarkAuthority(
                at: plan.source.fileURL,
                expecting: plan.expectation
            )) ??
            (try? captureWorkspaceMutationItemBookmarkAuthority(
                at: plan.destination.fileURL,
                expecting: plan.expectation
            ))
        installWorkspaceMutationTextRecovery(
            for: plan.records,
            reason: .indeterminateMutation
        )
        let context = relocationRecoveryContext(
            plan: plan,
            sourceParent: (sourceParentExpectation, sourceParentAuthority),
            destinationParent: (destinationParentExpectation, destinationParentAuthority),
            relocatedItem: relocatedItemAuthority
        )
        installWorkspaceRelocationRecovery(
            context, reason: reason, actualMovedExpectation: actualMovedExpectation
        )
        do {
            try persistWorkspaceMutationTextRecovery(for: plan.records.map(\.session))
        } catch {
            present(error, title: "Could Not Preserve Recovery Copy")
        }
    }

    func prepareWorkspaceRelocationRecoveryIntent(
        plan: WorkspaceRelocationPlan,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceRelocationRecoveryContext {
        let sourceParentAuthority = try captureWorkspaceMutationParentAuthority(
            for: plan.source, expecting: sourceParentExpectation
        )
        let relocatedItemAuthority = try captureWorkspaceMutationItemBookmarkAuthority(
            at: plan.source.fileURL,
            expecting: plan.expectation
        )
        let destinationParentAuthority = try captureWorkspaceMutationParentAuthority(
            for: plan.destination, expecting: destinationParentExpectation
        )
        installWorkspaceMutationTextRecovery(
            for: plan.records,
            reason: .indeterminateMutation
        )
        let context = relocationRecoveryContext(
            plan: plan,
            sourceParent: (sourceParentExpectation, sourceParentAuthority),
            destinationParent: (destinationParentExpectation, destinationParentAuthority),
            relocatedItem: relocatedItemAuthority
        )
        try persistRelocationRecoveryIntent(context)
        return context
    }

    private typealias RecoveryParent = (
        expectation: WorkspaceItemMutationExpectation,
        authority: WorkspaceMutationBookmarkAuthority?
    )

    private func relocationRecoveryContext(
        plan: WorkspaceRelocationPlan,
        sourceParent: RecoveryParent,
        destinationParent: RecoveryParent,
        relocatedItem: WorkspaceMutationBookmarkAuthority?
    ) -> WorkspaceRelocationRecoveryContext {
        let hasBothParents = sourceParent.authority != nil && destinationParent.authority != nil
        return WorkspaceRelocationRecoveryContext(
            id: UUID(),
            source: plan.source,
            destination: plan.destination,
            expectation: plan.expectation,
            sourceParentExpectation: sourceParent.expectation,
            destinationParentExpectation: destinationParent.expectation,
            sourceParentBookmarkData: sourceParent.authority?.bookmarkData,
            sourceParentDisplayURL: sourceParent.authority?.displayURL,
            sourceLeafName: sourceParent.authority?.location.relativePath,
            sourceParentAuthorityExpectation: sourceParent.expectation,
            sourceParentAuthorityLocation: sourceParent.authority?.location,
            destinationParentBookmarkData: destinationParent.authority?.bookmarkData,
            destinationParentDisplayURL: destinationParent.authority?.displayURL,
            destinationLeafName: destinationParent.authority?.location.relativePath,
            destinationParentAuthorityExpectation: destinationParent.expectation,
            destinationParentAuthorityLocation: destinationParent.authority?.location,
            relocatedItemBookmarkData: relocatedItem?.bookmarkData,
            relocatedItemDisplayURL: relocatedItem?.displayURL,
            relocatedItemAuthorityLocation: relocatedItem?.location,
            sessionCommitState: hasBothParents ? .pending : .unknown,
            reason: .namespaceChanged,
            actualMovedExpectation: nil,
            records: plan.records,
            remainingSessionIDs: Set(plan.records.map { ObjectIdentifier($0.session) })
        )
    }

    private func persistRelocationRecoveryIntent(_ context: WorkspaceRelocationRecoveryContext) throws {
        let sessions = context.records.map(\.session)
        var operationPersistenceError: Error?
        do {
            try persistWorkspaceMutationRecoveryIntent(.relocation(context))
        } catch {
            operationPersistenceError = error
        }

        // The operation record bundles every current editor snapshot, but an upsert can fail
        // before or after writing. Independently try every standalone text record even after
        // one failure; if the operation journal failed, quarantine is only safe when all of
        // these snapshots are known durable. No edit can advance during this MainActor loop.
        var textPersistenceError: Error?
        var persistedSessions: Set<ObjectIdentifier> = []
        for session in sessions
            where persistedSessions.insert(ObjectIdentifier(session)).inserted
        {
            do {
                try persistWorkspaceMutationTextRecovery(for: session)
            } catch {
                textPersistenceError = textPersistenceError ?? error
            }
        }

        if let operationPersistenceError {
            workspaceMutationRecoveries[context.id] = .relocation(context)
            if textPersistenceError == nil {
                quarantineWorkspaceMutationSessions(
                    recoveryID: context.id,
                    sessions: sessions
                )
            } else if let persistenceError = textPersistenceError {
                refreshWorkspaceMutationReconciliationPrompt()
                present(
                    persistenceError,
                    title: "Could Not Preserve Recovery Copy"
                )
            }
            throw operationPersistenceError
        }
        if let textPersistenceError {
            present(textPersistenceError, title: "Could Not Preserve Recovery Copy")
        }
    }

    func installWorkspaceRelocationRecovery(
        _ installedContext: WorkspaceRelocationRecoveryContext,
        reason: WorkspaceItemMutationFailure,
        actualMovedExpectation: WorkspaceItemMutationExpectation?
    ) {
        var context = installedContext
        context.reason = reason
        context.actualMovedExpectation = actualMovedExpectation
        let recovery: WorkspaceMutationRecoveryContext = .relocation(context)
        do {
            try persistAndInstallWorkspaceMutationRecovery(recovery)
        } catch {
            workspaceMutationRecoveries[context.id] = recovery
            present(error, title: "Could Not Preserve Workspace Recovery")
        }
        quarantineWorkspaceMutationSessions(
            recoveryID: context.id,
            sessions: context.records.map(\.session)
        )
    }

    func installWorkspaceRelocationCleanupRecovery(
        _ context: WorkspaceRelocationRecoveryContext
    ) {
        do {
            try persistAndInstallWorkspaceMutationRecovery(.relocation(context))
        } catch {
            workspaceMutationRecoveries[context.id] = .relocation(context)
            present(error, title: "Workspace Recovery Cleanup Needs Attention")
        }
        quarantineWorkspaceMutationSessions(
            recoveryID: context.id,
            sessions: context.records.map(\.session)
        )
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func reconcileWorkspaceRelocation(
        _ installedContext: WorkspaceRelocationRecoveryContext
    ) throws -> WorkspaceReconciliationResult {
        let recoveredContext = try restoreEscapedRelocationEntryIfNeeded(installedContext)
        let context = try reconcileUnexpectedRelocationEntryIfNeeded(recoveredContext)
        let records = context.records.filter {
            context.remainingSessionIDs.contains(ObjectIdentifier($0.session))
        }

        let preparedAuthorities: [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority]
        let targetURL: URL
        switch context.sessionCommitState {
        case .pending where workspaceRelocationPhaseTargetIsProven(context):
            targetURL = context.source.fileURL
            preparedAuthorities = try prepareRetainedImageAuthoritiesForRelocationRollback(records)
        case .committed where workspaceRelocationPhaseTargetIsProven(context):
            targetURL = context.destination.fileURL
            preparedAuthorities = try prepareRetainedImageAuthoritiesForCommittedRelocation(records)
        default:
            throw WorkspaceMutationError.indeterminateOperation(context.destination.fileURL, context.reason)
        }
        guard workspaceRelocationPhaseTargetIsProven(context) else {
            throw WorkspaceMutationError.indeterminateOperation(targetURL, context.reason)
        }
        for record in records {
            let sessionIdentity = ObjectIdentifier(record.session)
            if let prepared = preparedAuthorities[sessionIdentity] {
                editorImageAssetDocumentAuthorities[sessionIdentity] =
                    RetainedEditorImageAssetDocumentAuthority(prepared)
            }
        }
        try releaseWorkspaceMutationRecovery(id: context.id)
        clearResolvedWorkspaceMutationTextRecovery(for: records.map(\.session))
        return .relocation(records)
    }

    func prepareRetainedImageAuthoritiesForCommittedRelocation(
        _ records: [WorkspaceSessionRelocationRecord]
    ) throws -> [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority] {
        var prepared: [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority] = [:]
        for record in records {
            guard let binding = anchoredSessionFileBinding(for: record.session),
                  binding.identity == record.identity,
                  exactFileURLSpellingMatches(binding.location.fileURL, record.newURL)
            else {
                throw WorkspaceMutationError.unprovenSessionAuthority(record.newURL)
            }
            prepared[ObjectIdentifier(record.session)] =
                try prepareEditorImageAssetDocumentAuthority(
                    at: record.newLocation,
                    expecting: record.identity
                )
        }
        return prepared
    }

    func prepareRetainedImageAuthoritiesForRelocationRollback(
        _ records: [WorkspaceSessionRelocationRecord]
    ) throws -> [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority] {
        var prepared: [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority] = [:]
        for record in records {
            guard let binding = anchoredSessionFileBinding(for: record.session),
                  binding.identity == record.identity,
                  exactFileURLSpellingMatches(binding.location.fileURL, record.oldURL)
            else {
                throw WorkspaceMutationError.unprovenSessionAuthority(record.oldURL)
            }
            prepared[ObjectIdentifier(record.session)] =
                try prepareEditorImageAssetDocumentAuthority(
                    at: binding.location,
                    expecting: record.identity
                )
        }
        return prepared
    }
}
