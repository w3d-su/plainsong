import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func renameWorkspaceItem(
        at source: WorkspaceFileSystemLocation, to newName: String,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation
    ) throws {
        let destination = try workspaceRenameDestination(source: source, newName: newName)
        try executeWorkspaceRelocation(
            source: source, destination: destination, expectation: expectation,
            sourceParentExpectation: sourceParentExpectation, destinationParentExpectation: sourceParentExpectation
        ) { plan in
            registry.fileOperations.rename(
                source, to: newName, expecting: expectation, sourceParentExpectation: sourceParentExpectation,
                preparingCommit: { try self.prepareWorkspaceRelocationCommit(plan: plan, relocation: $0) }
            )
        }
    }

    func moveWorkspaceItem(
        at source: WorkspaceFileSystemLocation, toDirectoryRelativePath directoryRelativePath: String,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation
    ) throws {
        let destination = try workspaceMoveDestination(source: source, directoryRelativePath: directoryRelativePath)
        try executeWorkspaceRelocation(
            source: source, destination: destination, expectation: expectation,
            sourceParentExpectation: sourceParentExpectation, destinationParentExpectation: destinationParentExpectation
        ) { plan in
            registry.fileOperations.move(
                source, to: destination, expecting: expectation,
                sourceParentExpectation: sourceParentExpectation,
                destinationParentExpectation: destinationParentExpectation,
                preparingCommit: { try self.prepareWorkspaceRelocationCommit(plan: plan, relocation: $0) }
            )
        }
    }

    // swiftlint:disable:next function_parameter_count
    private func executeWorkspaceRelocation(
        source: WorkspaceFileSystemLocation, destination: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation,
        perform: (WorkspaceRelocationPlan) -> WorkspaceItemMutationOutcome<PreparedWorkspaceRelocationCommit>
    ) throws {
        guard destination != source else { return }
        let plan = try prepareWorkspaceRelocationPlan(
            source: source,
            destination: destination,
            expectation: expectation
        )
        try beginWorkspaceNamespaceMutation(plan.records.map(\.session))
        defer {
            endWorkspaceNamespaceMutation(plan.records.map(\.session))
            resumeWorkspaceRelocationWork(plan.records)
            drainWorkspaceMutationRefreshIfNeeded()
        }
        let recoveryIntent = try prepareWorkspaceRelocationRecoveryIntent(
            plan: plan, sourceParentExpectation: sourceParentExpectation,
            destinationParentExpectation: destinationParentExpectation
        )
        try finishWorkspaceRelocation(perform(plan), plan: plan, recoveryIntent: recoveryIntent)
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
        let stagingPlan = try registry.fileOperations.makeTrashStagingPlan(for: source)
        try beginWorkspaceNamespaceMutation(records.map(\.session))
        defer {
            endWorkspaceNamespaceMutation(records.map(\.session))
            resumeWorkspaceTrashWork(records)
            drainWorkspaceMutationRefreshIfNeeded()
        }
        installWorkspaceMutationTextRecovery(for: records, reason: .trash)
        do { try persistWorkspaceMutationTextRecovery(for: records.map(\.session)) } catch {
            finishWorkspaceMutationTextRecoveryAfterNotTrashed(records)
            throw error
        }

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
        do { recoveryIntent = try prepareWorkspaceTrashRecoveryIntent(initialIntent) } catch {
            finishWorkspaceMutationTextRecoveryAfterNotTrashed(records)
            throw error
        }

        let outcome = await registry.fileOperations.trash(
            source, expecting: expectation, sourceParentExpectation: sourceParentExpectation, stagingPlan: stagingPlan
        )
        switch outcome {
        case let .notTrashed(item):
            try handleNotTrashedOutcome(
                item, source: source, expectation: expectation, records: records, recoveryIntent: recoveryIntent
            )
        case let .trashed(item):
            try handleTrashedOutcome(
                item, source: source, expectation: expectation, records: records, recoveryIntent: recoveryIntent
            )
        case let .trashStateIndeterminate(indeterminate):
            recordWorkspaceTrashCleanupState(indeterminate.stagingCleanupState)
            installWorkspaceTrashRecovery(recoveryIntent, outcome: indeterminate)
            throw WorkspaceMutationError.indeterminateOperation(
                indeterminate.recoveryLocation?.fileURL ?? source.fileURL, indeterminate.reason
            )
        }
    }

    private func handleNotTrashedOutcome(
        _ item: WorkspaceNotTrashedItem, source: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation, records: [WorkspaceTrashSessionRecord],
        recoveryIntent: WorkspaceTrashRecoveryContext
    ) throws {
        recordWorkspaceTrashCleanupState(item.stagingCleanupState)
        guard item.source == source, item.expectation == expectation else {
            installWorkspaceTrashRecovery(
                recoveryIntent, reason: .namespaceChanged, cleanupState: item.stagingCleanupState
            )
            throw WorkspaceMutationError.indeterminateOperation(source.fileURL, .namespaceChanged)
        }
        func cleanup(_ base: WorkspaceTrashRecoveryContext) -> WorkspaceTrashRecoveryContext {
            var copy = base
            copy.reason = item.reason
            copy.recoveryLocation = nil
            copy.cleanupState = item.stagingCleanupState
            return copy
        }
        try ensureMutationRecoveryTextDurableOrFallback(
            .trash(recoveryIntent), onFallback: { self.installWorkspaceTrashCleanupRecovery(cleanup(recoveryIntent)) },
            indeterminateURL: source.fileURL, indeterminateFailure: item.reason
        )
        let verified: WorkspaceTrashRecoveryContext
        do {
            verified = try resolveWorkspaceTrashAuthorities(recoveryIntent)
            guard workspaceTrashSourceIsSoleExpectedLocation(verified) else {
                throw WorkspaceMutationError.indeterminateOperation(source.fileURL, item.reason)
            }
        } catch {
            installWorkspaceTrashRecovery(
                cleanup(recoveryIntent), reason: item.reason, cleanupState: item.stagingCleanupState
            )
            throw error
        }
        finishWorkspaceMutationTextRecoveryAfterNotTrashed(records)
        try finalizeAndRemoveMutationRecovery(
            id: recoveryIntent.id, verifiedRecovery: .trash(verified),
            onCleanupFailure: { self.installWorkspaceTrashCleanupRecovery(cleanup(verified)) },
            indeterminateURL: source.fileURL, indeterminateFailure: item.reason
        )
        throw WorkspaceMutationError.operationFailed(item.reason, source.fileURL)
    }

    // swiftlint:disable:next function_body_length
    private func handleTrashedOutcome(
        _ item: WorkspaceTrashedItem, source: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation, records: [WorkspaceTrashSessionRecord],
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
        func cleanup(_ base: WorkspaceTrashRecoveryContext) -> WorkspaceTrashRecoveryContext {
            var copy = base
            copy.reason = .namespaceChanged
            copy.recoveryLocation = nil
            copy.cleanupState = item.stagingCleanupState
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
            terminal.recoveryLocation = nil
            terminal.cleanupState = item.stagingCleanupState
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
            installWorkspaceTrashCleanupRecovery(cleanup(committed))
            throw error
        }
        try finalizeAndRemoveMutationRecovery(
            id: recoveryIntent.id, verifiedRecovery: .trash(verified),
            onCleanupFailure: { self.installWorkspaceTrashCleanupRecovery(cleanup(verified)) },
            indeterminateURL: item.trashURL, indeterminateFailure: .namespaceChanged
        )
    }

    // MARK: - Namespace Mutation Fence & Refresh Drain

    func beginWorkspaceNamespaceMutation(
        _ sessions: [DocumentSession], allowingExistingRecovery: Bool = false
    ) throws {
        try validateWorkspaceMutationRecoveryStoresLoaded()
        if !allowingExistingRecovery, let recovery = nextWorkspaceMutationRecovery() {
            throw WorkspaceMutationError.indeterminateSession(recovery.sourceURL)
        }
        guard registry.workspaceMutationNamespaceDepth == 0
        else { throw WorkspaceMutationError.operationAlreadyInProgress }
        guard workspaceRootContext.workspaceImageAssetInsertionCount == 0
        else { throw WorkspaceMutationError.imageInsertionInProgress }
        registry.workspaceMutationNamespaceDepth = 1
        workspaceRootContext.workspaceMutationRefreshPending = true
        workspaceRootContext.workspaceMutationExternalRefreshPending = false
        workspaceRootContext.workspaceMutationRefreshRootAuthority = workspaceRootContext.workspaceSearchRootAuthority
        _ = advanceWorkspaceGeneration()
        workspaceRootContext.workspaceReloadTask?.cancel()
        workspaceRootContext.workspaceReloadTask = nil
        for facade in sharedWorkspaceFacades {
            facade.windowState.completionWorkspaceTask?.cancel()
            facade.windowState.completionWorkspaceTask = nil
        }
        var seen: Set<ObjectIdentifier> = []
        for session in sessions where seen.insert(ObjectIdentifier(session)).inserted {
            let id = ObjectIdentifier(session)
            registry.setMutationWriteFence(true, for: id)
            cancelAutosave(for: session)
            registry.cancelExternalDiskInspectionTask(for: id)
            supersedeExternalResolutionRead(for: session)
            _ = advanceSessionLifecycle(for: session)
            _ = advanceExternalDiskEventGeneration(for: session)
        }
        publishNamespaceMutationToEditors()
    }

    func endWorkspaceNamespaceMutation(_: [DocumentSession]) {
        precondition(registry.workspaceMutationNamespaceDepth == 1)
        registry.clearAllMutationWriteFences()
        registry.workspaceMutationNamespaceDepth = 0
        publishNamespaceMutationToEditors()
    }

    /// Image insertion checks the registry-wide depth, even in a different root. Refresh each
    /// shown session once, after the write fences are in place or have all been released.
    private func publishNamespaceMutationToEditors() {
        for session in registry.sessions(from: [.windowDocuments]) {
            session.objectWillChange.send()
        }
    }

    func drainWorkspaceMutationRefreshIfNeeded() {
        guard registry.workspaceMutationNamespaceDepth == 0 else { return }
        var contexts = registry.activeWorkspaceRoots
        if !contexts.contains(where: { $0 === workspaceRootContext }) { contexts.append(workspaceRootContext) }
        for context in contexts where context.workspaceMutationRefreshPending {
            let facade = context.facades.first ?? (context === workspaceRootContext ? self : nil)
            facade?.drainThisWorkspaceMutationRefresh()
        }
    }

    private func drainThisWorkspaceMutationRefresh() {
        workspaceRootContext.workspaceMutationRefreshPending = false
        let inspectManaged = workspaceRootContext.workspaceMutationExternalRefreshPending
        workspaceRootContext.workspaceMutationExternalRefreshPending = false
        let retainedAuthority = workspaceRootContext.workspaceMutationRefreshRootAuthority
        workspaceRootContext.workspaceMutationRefreshRootAuthority = nil
        if let retainedAuthority {
            refreshWorkspaceAfterNamespaceMutation(using: retainedAuthority, inspectManagedSessions: inspectManaged)
        } else {
            refreshWorkspaceAfterFileSystemChange()
        }
    }
}
