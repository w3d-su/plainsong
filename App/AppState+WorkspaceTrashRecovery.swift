import Foundation
import WorkspaceKit

@MainActor
extension AppState {
    func installWorkspaceTrashRecovery(
        _ installedContext: WorkspaceTrashRecoveryContext,
        reason: WorkspaceItemMutationFailure,
        reportedTrashURL: URL? = nil,
        cleanupState: WorkspaceTrashStagingCleanupState
    ) {
        installWorkspaceTrashRecovery(installedContext, outcome: WorkspaceIndeterminateItemTrash(
            source: installedContext.source,
            expectation: installedContext.expectation,
            reason: reason,
            recoveryLocation: nil,
            reportedTrashURL: reportedTrashURL,
            stagingCleanupState: cleanupState
        ))
    }

    func installWorkspaceTrashRecovery(
        _ installedContext: WorkspaceTrashRecoveryContext,
        outcome: WorkspaceIndeterminateItemTrash
    ) {
        var context = installedContext
        context.reason = outcome.reason
        context.recoveryLocation = outcome.recoveryLocation
        context.reportedTrashURL = outcome.reportedTrashURL
        context.cleanupState = outcome.stagingCleanupState
        context.actualStagedExpectation = outcome.actualStagedExpectation
        if let actualStagedExpectation = outcome.actualStagedExpectation {
            context.actualStagedEntryRecoveryLocation =
                actualStagedExpectation == context.expectation
                    ? nil
                    : context.source
        }
        context = workspaceTrashRecoveryContextCapturingReportedAuthorityIfPossible(
            context
        )
        let recovery: WorkspaceMutationRecoveryContext = .trash(context)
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

    func installWorkspaceTrashCleanupRecovery(
        _ context: WorkspaceTrashRecoveryContext
    ) {
        var cleanup = WorkspaceTrashRecoveryContext(
            id: context.id,
            source: context.source,
            expectation: context.expectation,
            sourceParentExpectation: context.sourceParentExpectation,
            sourceParentBookmarkData: context.sourceParentBookmarkData,
            sourceParentDisplayURL: context.sourceParentDisplayURL,
            sourceLeafName: context.sourceLeafName,
            sourceParentAuthorityExpectation:
            context.sourceParentAuthorityExpectation,
            sourceParentAuthorityLocation: context.sourceParentAuthorityLocation,
            expectedItemBookmarkData: context.expectedItemBookmarkData,
            expectedItemDisplayURL: context.expectedItemDisplayURL,
            expectedItemAuthorityLocation: context.expectedItemAuthorityLocation,
            sessionCommitState: context.sessionCommitState,
            reason: context.reason,
            recoveryLocation: context.recoveryLocation,
            reportedTrashURL: context.reportedTrashURL,
            reportedTrashBookmarkData: context.reportedTrashBookmarkData,
            reportedTrashAuthorityLocation: context.reportedTrashAuthorityLocation,
            cleanupState: context.cleanupState,
            actualStagedExpectation: context.actualStagedExpectation,
            actualStagedEntryRecoveryLocation:
            context.actualStagedEntryRecoveryLocation,
            records: [],
            remainingSessionIDs: []
        )
        cleanup = workspaceTrashRecoveryContextCapturingReportedAuthorityIfPossible(
            cleanup
        )
        do {
            try persistAndInstallWorkspaceMutationRecovery(.trash(cleanup))
        } catch {
            workspaceMutationRecoveries[cleanup.id] = .trash(cleanup)
            present(error, title: "Workspace Recovery Cleanup Needs Attention")
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func installWorkspaceTrashRecovery(
        outcome: WorkspaceIndeterminateItemTrash,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        records: [WorkspaceTrashSessionRecord]
    ) {
        installWorkspaceMutationTextRecovery(
            for: records,
            reason: .indeterminateMutation
        )
        let recoveryID = UUID()
        let remainingSessionIDs = Set(records.map { ObjectIdentifier($0.session) })
        var context = WorkspaceTrashRecoveryContext(
            id: recoveryID,
            source: outcome.source,
            expectation: outcome.expectation,
            sourceParentExpectation: sourceParentExpectation,
            sessionCommitState: .unknown,
            reason: outcome.reason,
            recoveryLocation: outcome.recoveryLocation,
            reportedTrashURL: outcome.reportedTrashURL,
            reportedTrashBookmarkData: nil,
            reportedTrashAuthorityLocation: nil,
            cleanupState: outcome.stagingCleanupState,
            actualStagedExpectation: outcome.actualStagedExpectation,
            actualStagedEntryRecoveryLocation: outcome.actualStagedExpectation == nil ? nil : outcome.source,
            records: records,
            remainingSessionIDs: remainingSessionIDs
        )
        context = workspaceTrashRecoveryContextCapturingReportedAuthorityIfPossible(
            context
        )
        let recovery: WorkspaceMutationRecoveryContext = .trash(context)
        do {
            try persistAndInstallWorkspaceMutationRecovery(recovery)
        } catch {
            workspaceMutationRecoveries[recoveryID] = recovery
            present(error, title: "Could Not Preserve Workspace Recovery")
        }
        quarantineWorkspaceMutationSessions(
            recoveryID: recoveryID,
            sessions: records.map(\.session)
        )
        do {
            try persistWorkspaceMutationTextRecovery(for: records.map(\.session))
        } catch {
            present(error, title: "Could Not Preserve Recovery Copy")
        }
    }

    func reconcileWorkspaceTrash(
        _ installedContext: WorkspaceTrashRecoveryContext
    ) throws -> WorkspaceReconciliationResult {
        let resolvedContext = try resolveWorkspaceTrashAuthorities(installedContext)
        let context = try reconcileUnexpectedTrashStagingEntryIfNeeded(resolvedContext)
        let records = context.records.filter {
            context.remainingSessionIDs.contains(ObjectIdentifier($0.session))
        }

        if workspaceTrashSourceIsSoleExpectedLocation(context) {
            let preparedAuthorities = try prepareRetainedImageAuthoritiesForTrashRollback(
                records
            )
            guard workspaceTrashSourceIsSoleExpectedLocation(context) else {
                throw WorkspaceMutationError.indeterminateOperation(
                    context.source.fileURL,
                    context.reason
                )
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
            removeEmptiedWorkspaceTrashStaging(context)
            return .trashRestored(records)
        }

        if try restoreWorkspaceTrashRecoveryLocationIfPossible(context) {
            return try reconcileWorkspaceTrash(context)
        }

        if provenReportedTrashLocation(context) != nil {
            try releaseWorkspaceMutationRecovery(id: context.id)
            finishWorkspaceTrash(records)
            removeEmptiedWorkspaceTrashStaging(context)
            return .trashFinished(records)
        }

        throw WorkspaceMutationError.indeterminateOperation(
            context.source.fileURL,
            context.reason
        )
    }

    /// Once recovery has proven where the item is, removes the staging directory a Trash left
    /// behind (an interrupted or failed recycler handoff). Only an empty directory is removed;
    /// one that cannot be emptied stays and is reported like any staging leftover.
    ///
    /// The source is never a candidate, although it is also a recovery location: an item trashed
    /// from inside an earlier attempt's leftover staging folder has that folder as its parent,
    /// which this recovery neither reports nor removes.
    func removeEmptiedWorkspaceTrashStaging(_ context: WorkspaceTrashRecoveryContext) {
        var visited: Set<WorkspaceFileSystemLocation> = []
        for stagedLocation in [context.stagingCleanupLocation, context.recoveryLocation]
            .compactMap(\.self)
            where stagedLocation != context.source &&
            visited.insert(stagedLocation).inserted &&
            WorkspaceAnchoredItemTrasher.stagingDirectory(containing: stagedLocation) != nil
        {
            let cleanupState = WorkspaceAnchoredItemTrasher.removeEmptyStagingDirectory(
                containing: stagedLocation
            )
            if cleanupState == .removed {
                forgetWorkspaceTrashCleanupNotices(stagedAt: stagedLocation)
            }
            recordWorkspaceTrashCleanupState(cleanupState)
        }
    }

    func prepareRetainedImageAuthoritiesForTrashRollback(
        _ records: [WorkspaceTrashSessionRecord]
    ) throws -> [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority] {
        var prepared: [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority] = [:]
        for record in records {
            prepared[ObjectIdentifier(record.session)] =
                try prepareEditorImageAssetDocumentAuthority(
                    at: record.oldLocation,
                    expecting: record.identity
                )
        }
        return prepared
    }
}
