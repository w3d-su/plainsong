import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func renameWorkspaceItem(
        at source: WorkspaceFileSystemLocation,
        to newName: String,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation
    ) throws {
        let destination = try workspaceRenameDestination(source: source, newName: newName)
        guard destination != source else { return }
        let plan = try prepareWorkspaceRelocationPlan(
            source: source, destination: destination, expectation: expectation
        )
        try beginWorkspaceNamespaceMutation(plan.records)
        defer {
            endWorkspaceNamespaceMutation(plan.records)
            resumeWorkspaceRelocationWork(plan.records)
            drainWorkspaceMutationRefreshIfNeeded()
        }
        let recoveryIntent = try prepareWorkspaceRelocationRecoveryIntent(
            plan: plan,
            sourceParentExpectation: sourceParentExpectation,
            destinationParentExpectation: sourceParentExpectation
        )
        let outcome = fileOperations.rename(
            source, to: newName, expecting: expectation,
            sourceParentExpectation: sourceParentExpectation,
            preparingCommit: { try self.prepareWorkspaceRelocationCommit(plan: plan, relocation: $0) }
        )
        try finishWorkspaceRelocation(outcome, plan: plan, recoveryIntent: recoveryIntent)
    }

    func moveWorkspaceItem(
        at source: WorkspaceFileSystemLocation,
        toDirectoryRelativePath directoryRelativePath: String,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation
    ) throws {
        let destination = try workspaceMoveDestination(
            source: source, directoryRelativePath: directoryRelativePath
        )
        guard destination != source else { return }
        let plan = try prepareWorkspaceRelocationPlan(
            source: source, destination: destination, expectation: expectation
        )
        try beginWorkspaceNamespaceMutation(plan.records)
        defer {
            endWorkspaceNamespaceMutation(plan.records)
            resumeWorkspaceRelocationWork(plan.records)
            drainWorkspaceMutationRefreshIfNeeded()
        }
        let recoveryIntent = try prepareWorkspaceRelocationRecoveryIntent(
            plan: plan,
            sourceParentExpectation: sourceParentExpectation,
            destinationParentExpectation: destinationParentExpectation
        )
        let outcome = fileOperations.move(
            source, to: destination, expecting: expectation,
            sourceParentExpectation: sourceParentExpectation,
            destinationParentExpectation: destinationParentExpectation,
            preparingCommit: { try self.prepareWorkspaceRelocationCommit(plan: plan, relocation: $0) }
        )
        try finishWorkspaceRelocation(outcome, plan: plan, recoveryIntent: recoveryIntent)
    }

    func trashWorkspaceItem(
        at source: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation
    ) async throws {
        let records = try prepareWorkspaceTrashRecords(source: source, expectation: expectation)
        if let dirty = records.first(where: { $0.session.isDirty }) {
            throw WorkspaceMutationError.unsavedChanges(dirty.oldURL)
        }
        let stagingPlan = try fileOperations.makeTrashStagingPlan(for: source)
        try beginWorkspaceNamespaceMutation(records.map(\.session))
        defer {
            endWorkspaceNamespaceMutation(records.map(\.session))
            resumeWorkspaceTrashWork(records)
            drainWorkspaceMutationRefreshIfNeeded()
        }
        installWorkspaceMutationTextRecovery(for: records, reason: .trash)
        do { try persistWorkspaceMutationTextRecovery(for: records.map(\.session)) }
        catch { finishWorkspaceMutationTextRecoveryAfterNotTrashed(records); throw error }

        let initialIntent = WorkspaceTrashRecoveryContext(
            id: UUID(), source: source, expectation: expectation,
            sourceParentExpectation: sourceParentExpectation, reason: .namespaceChanged,
            recoveryLocation: stagingPlan.stagingLocation, reportedTrashURL: nil,
            reportedTrashBookmarkData: nil, reportedTrashAuthorityLocation: nil,
            cleanupState: .removalIndeterminate(stagingPlan.stagingLocation),
            actualStagedExpectation: nil, actualStagedEntryRecoveryLocation: nil,
            records: records, remainingSessionIDs: Set(records.map { ObjectIdentifier($0.session) })
        )
        let recoveryIntent: WorkspaceTrashRecoveryContext
        do { recoveryIntent = try prepareWorkspaceTrashRecoveryIntent(initialIntent) }
        catch { finishWorkspaceMutationTextRecoveryAfterNotTrashed(records); throw error }

        let outcome = await fileOperations.trash(
            source, expecting: expectation,
            sourceParentExpectation: sourceParentExpectation, stagingPlan: stagingPlan
        )
        switch outcome {
        case let .notTrashed(item):
            try handleNotTrashedOutcome(item, source: source, expectation: expectation, records: records, recoveryIntent: recoveryIntent)
        case let .trashed(item):
            try handleTrashedOutcome(item, source: source, expectation: expectation, records: records, recoveryIntent: recoveryIntent)
        case let .trashStateIndeterminate(indeterminate):
            recordWorkspaceTrashCleanupState(indeterminate.stagingCleanupState)
            installWorkspaceTrashRecovery(recoveryIntent, outcome: indeterminate)
            throw WorkspaceMutationError.indeterminateOperation(
                indeterminate.recoveryLocation?.fileURL ?? source.fileURL, indeterminate.reason
            )
        }
    }

    private func handleNotTrashedOutcome(
        _ item: WorkspaceNotTrashedItem,
        source: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation,
        records: [WorkspaceTrashSessionRecord],
        recoveryIntent: WorkspaceTrashRecoveryContext
    ) throws {
        recordWorkspaceTrashCleanupState(item.stagingCleanupState)
        guard item.source == source, item.expectation == expectation else {
            installWorkspaceTrashRecovery(recoveryIntent, reason: .namespaceChanged, cleanupState: item.stagingCleanupState)
            throw WorkspaceMutationError.indeterminateOperation(source.fileURL, .namespaceChanged)
        }
        func cleanupIntent(from base: WorkspaceTrashRecoveryContext) -> WorkspaceTrashRecoveryContext {
            var copy = base
            copy.reason = item.reason; copy.recoveryLocation = nil; copy.cleanupState = item.stagingCleanupState
            return copy
        }
        try ensureMutationRecoveryTextDurableOrFallback(
            .trash(recoveryIntent),
            onFallback: { self.installWorkspaceTrashCleanupRecovery(cleanupIntent(from: recoveryIntent)) },
            indeterminateURL: source.fileURL, indeterminateFailure: item.reason
        )
        let verified: WorkspaceTrashRecoveryContext
        do {
            verified = try resolveWorkspaceTrashAuthorities(recoveryIntent)
            guard workspaceTrashSourceIsSoleExpectedLocation(verified) else {
                throw WorkspaceMutationError.indeterminateOperation(source.fileURL, item.reason)
            }
        } catch {
            installWorkspaceTrashRecovery(cleanupIntent(from: recoveryIntent), reason: item.reason, cleanupState: item.stagingCleanupState)
            throw error
        }
        finishWorkspaceMutationTextRecoveryAfterNotTrashed(records)
        try finalizeAndRemoveMutationRecovery(
            id: recoveryIntent.id, verifiedRecovery: .trash(verified),
            onCleanupFailure: { self.installWorkspaceTrashCleanupRecovery(cleanupIntent(from: verified)) },
            indeterminateURL: source.fileURL, indeterminateFailure: item.reason
        )
        throw WorkspaceMutationError.operationFailed(item.reason, source.fileURL)
    }

    private func handleTrashedOutcome(
        _ item: WorkspaceTrashedItem,
        source: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation,
        records: [WorkspaceTrashSessionRecord],
        recoveryIntent: WorkspaceTrashRecoveryContext
    ) throws {
        guard item.source == source, item.expectation == expectation else {
            installWorkspaceTrashRecovery(
                recoveryIntent, reason: .namespaceChanged,
                reportedTrashURL: item.trashURL, cleanupState: item.stagingCleanupState
            )
            throw WorkspaceMutationError.indeterminateOperation(source.fileURL, .namespaceChanged)
        }
        recordWorkspaceTrashCleanupState(item.stagingCleanupState)
        func cleanupIntent(from base: WorkspaceTrashRecoveryContext) -> WorkspaceTrashRecoveryContext {
            var copy = base
            copy.reason = .namespaceChanged; copy.recoveryLocation = nil; copy.cleanupState = item.stagingCleanupState
            return copy
        }
        try ensureMutationRecoveryTextDurableOrFallback(
            .trash(recoveryIntent),
            onFallback: {
                self.installWorkspaceTrashRecovery(
                    recoveryIntent, reason: .namespaceChanged,
                    reportedTrashURL: item.trashURL, cleanupState: item.stagingCleanupState
                )
            },
            indeterminateURL: item.trashURL, indeterminateFailure: .namespaceChanged
        )
        let committed: WorkspaceTrashRecoveryContext
        do {
            var terminal = recoveryIntent
            terminal.recoveryLocation = nil; terminal.cleanupState = item.stagingCleanupState
            committed = try prepareWorkspaceTrashCommittedRecovery(terminal, reportedTrashURL: item.trashURL)
        } catch {
            installWorkspaceTrashRecovery(
                recoveryIntent, reason: .namespaceChanged,
                reportedTrashURL: item.trashURL, cleanupState: item.stagingCleanupState
            )
            throw WorkspaceMutationError.indeterminateOperation(item.trashURL, .namespaceChanged)
        }
        finishWorkspaceTrash(records)
        let verified: WorkspaceTrashRecoveryContext
        do {
            verified = try resolveWorkspaceTrashAuthorities(committed)
            guard provenReportedTrashLocation(verified) != nil else {
                throw WorkspaceMutationError.indeterminateOperation(item.trashURL, .namespaceChanged)
            }
        } catch {
            installWorkspaceTrashCleanupRecovery(cleanupIntent(from: committed))
            throw error
        }
        try finalizeAndRemoveMutationRecovery(
            id: recoveryIntent.id, verifiedRecovery: .trash(verified),
            onCleanupFailure: { self.installWorkspaceTrashCleanupRecovery(cleanupIntent(from: verified)) },
            indeterminateURL: item.trashURL, indeterminateFailure: .namespaceChanged
        )
    }
}
