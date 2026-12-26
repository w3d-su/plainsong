import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func renameWorkspaceItem(
        at source: FSLocation, to newName: String, expecting exp: ItemExp, sourceParentExpectation: ItemExp
    ) throws {
        let dest = try workspaceRenameDestination(source: source, newName: newName)
        try executeRelocation(
            source: source,
            dest: dest,
            exp: exp,
            parents: (sourceParentExpectation, sourceParentExpectation)
        ) { plan in
            registry.fileOperations.rename(
                source, to: newName, expecting: exp, sourceParentExpectation: sourceParentExpectation,
                preparingCommit: { try self.prepareWorkspaceRelocationCommit(plan: plan, relocation: $0) }
            )
        }
    }

    func moveWorkspaceItem(
        at source: FSLocation, toDirectoryRelativePath dirPath: String,
        expecting exp: ItemExp, sourceParentExpectation srcP: ItemExp, destinationParentExpectation dstP: ItemExp
    ) throws {
        let dest = try workspaceMoveDestination(source: source, directoryRelativePath: dirPath)
        try executeRelocation(source: source, dest: dest, exp: exp, parents: (srcP, dstP)) { plan in
            registry.fileOperations.move(
                source, to: dest, expecting: exp, sourceParentExpectation: srcP, destinationParentExpectation: dstP,
                preparingCommit: { try self.prepareWorkspaceRelocationCommit(plan: plan, relocation: $0) }
            )
        }
    }

    private func executeRelocation(
        source: FSLocation, dest: FSLocation, exp: ItemExp, parents: (ItemExp, ItemExp),
        perform: (WorkspaceRelocationPlan) -> WorkspaceItemMutationOutcome<PreparedWorkspaceRelocationCommit>
    ) throws {
        guard dest != source else { return }
        let plan = try prepareWorkspaceRelocationPlan(source: source, destination: dest, expectation: exp)
        try withWorkspaceNamespaceMutation(
            plan.records.map(\.session), onEnd: { resumeWorkspaceRelocationWork(plan.records) },
            body: {
                let intent = try prepareWorkspaceRelocationRecoveryIntent(
                    plan: plan, sourceParentExpectation: parents.0, destinationParentExpectation: parents.1
                )
                try finishWorkspaceRelocation(perform(plan), plan: plan, recoveryIntent: intent)
            }
        )
    }

    func prepareWorkspaceRelocationCommit(
        plan: WorkspaceRelocationPlan, relocation: WorkspaceItemRelocation
    ) throws -> PreparedWorkspaceRelocationCommit {
        guard relocation.source == plan.source, relocation.destination == plan.destination,
              relocation.expectation == plan.expectation
        else { throw MutErr.unexpectedDestination(relocation.destination.fileURL) }
        var authorities: [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority] = [:]
        for rec in plan.records {
            authorities[ObjectIdentifier(rec.session)] = try prepareEditorImageAssetDocumentAuthority(
                at: rec.newLocation, expecting: rec.identity
            )
        }
        return .init(imageAuthorities: authorities)
    }

    func finishWorkspaceRelocation(
        _ outcome: WorkspaceItemMutationOutcome<PreparedWorkspaceRelocationCommit>,
        plan: WorkspaceRelocationPlan, recoveryIntent: WorkspaceRelocationRecoveryContext
    ) throws {
        switch outcome {
        case let .notMoved(failure): try finishNotMovedRelocation(failure, plan: plan, intent: recoveryIntent)
        case let .movedAndDurable(reloc, prepared):
            try finishMovedRelocation(reloc, prepared: prepared, plan: plan, intent: recoveryIntent)
        case let .movedButIndeterminate(ind):
            installWorkspaceRelocationRecovery(
                recoveryIntent, reason: ind.reason, actualMovedExpectation: ind.actualMovedExpectation
            )
            throw MutErr.indeterminateOperation(ind.relocation.destination.fileURL, ind.reason)
        }
    }

    private func finishNotMovedRelocation(
        _ failure: WorkspaceItemMutationFailure, plan: WorkspaceRelocationPlan,
        intent: WorkspaceRelocationRecoveryContext
    ) throws {
        let url = plan.source.fileURL
        let cleanup: (WorkspaceRelocationRecoveryContext) -> Void = {
            var copy = $0; copy.data.reason = failure; self.installWorkspaceRelocationCleanupRecovery(copy)
        }
        try ensureMutationRecoveryTextDurableOrFallback(
            .relocation(intent), onFallback: { cleanup(intent) }, indeterminateURL: url, indeterminateFailure: failure
        )
        let verified: WorkspaceRelocationRecoveryContext
        do { verified = try proveRelocationPhase(intent) } catch { cleanup(intent); throw MutErr.indeterminateOperation(
            url,
            failure
        ) }
        try finalizeAndRemoveMutationRecovery(
            id: intent.id, verifiedRecovery: .relocation(verified), onCleanupFailure: { cleanup(verified) },
            indeterminateURL: url, indeterminateFailure: failure
        )
        clearResolvedWorkspaceMutationTextRecovery(for: plan.records.map(\.session))
        throw MutErr.operationFailed(failure, url)
    }

    private func finishMovedRelocation(
        _ reloc: WorkspaceItemRelocation, prepared: PreparedWorkspaceRelocationCommit,
        plan: WorkspaceRelocationPlan, intent: WorkspaceRelocationRecoveryContext
    ) throws {
        let installFallback: () -> Void = {
            self.installWorkspaceRelocationRecovery(intent, reason: .namespaceChanged, actualMovedExpectation: nil)
        }
        guard reloc.source == plan.source, reloc.destination == plan.destination, reloc.expectation == plan.expectation
        else { installFallback(); throw MutErr.unexpectedDestination(reloc.destination.fileURL) }
        let url = reloc.destination.fileURL
        let cleanup: (WorkspaceRelocationRecoveryContext) -> Void = {
            var copy = $0; copy.data.reason = .namespaceChanged; self.installWorkspaceRelocationCleanupRecovery(copy)
        }
        try ensureMutationRecoveryTextDurableOrFallback(
            .relocation(intent), onFallback: installFallback, indeterminateURL: url,
            indeterminateFailure: .namespaceChanged
        )
        var committed = intent; committed.data.sessionCommitPhase = .committedCleanup
        do { try persistWorkspaceMutationRecoveryIntent(.relocation(committed)) } catch {
            installFallback(); throw MutErr.indeterminateOperation(url, .namespaceChanged)
        }
        commitWorkspaceSessionRelocations(
            plan.records,
            relocatedSessionPolicy: plan.relocatedSessionPolicy,
            preparedCommit: prepared
        )
        let verified: WorkspaceRelocationRecoveryContext
        do { verified = try proveRelocationPhase(committed) } catch {
            cleanup(committed); throw MutErr.indeterminateOperation(url, .namespaceChanged)
        }
        try ensureMutationRecoveryTextDurableOrFallback(
            .relocation(verified), onFallback: { cleanup(verified) }, indeterminateURL: url,
            indeterminateFailure: .namespaceChanged
        )
        try finalizeAndRemoveMutationRecovery(
            id: intent.id, verifiedRecovery: .relocation(verified), onCleanupFailure: { cleanup(verified) },
            indeterminateURL: url, indeterminateFailure: .namespaceChanged
        )
    }

    func trashWorkspaceItem(
        at source: FSLocation,
        expecting exp: ItemExp,
        sourceParentExpectation srcP: ItemExp
    ) async throws {
        let records = try prepareWorkspaceTrashRecords(source: source, expectation: exp)
        if let dirty = records.first(where: { $0.session.isDirty }) { throw MutErr.unsavedChanges(dirty.oldURL) }
        let stagingPlan = try registry.fileOperations.makeTrashStagingPlan(for: source)
        try beginWorkspaceNamespaceMutation(records.map(\.session))
        defer {
            endWorkspaceNamespaceMutation(records
                .map(\.session)); resumeWorkspaceTrashWork(records); drainWorkspaceMutationRefreshIfNeeded()
        }
        let intent = try prepareTrashMutationIntent(
            source: source, exp: exp, srcParent: srcP, staging: stagingPlan.stagingLocation, records: records
        )
        let outcome = await registry.fileOperations.trash(
            source, expecting: exp, sourceParentExpectation: srcP, stagingPlan: stagingPlan
        )
        switch outcome {
        case let .notTrashed(item): try finishNotTrashed(item, records: records, intent: intent)
        case let .trashed(item): try finishTrashed(item, records: records, intent: intent)
        case let .trashStateIndeterminate(ind):
            recordWorkspaceTrashCleanupState(ind.stagingCleanupState); installWorkspaceTrashRecovery(
                intent,
                outcome: ind
            )
            throw MutErr.indeterminateOperation(ind.recoveryLocation?.fileURL ?? source.fileURL, ind.reason)
        }
    }

    private func finishNotTrashed(
        _ item: WorkspaceNotTrashedItem, records: [WorkspaceTrashSessionRecord], intent: WorkspaceTrashRecoveryContext
    ) throws {
        recordWorkspaceTrashCleanupState(item.stagingCleanupState)
        guard item.source == intent.source, item.expectation == intent.data.expectation.runtimeValue else {
            installWorkspaceTrashRecovery(intent, reason: .namespaceChanged, cleanupState: item.stagingCleanupState)
            throw MutErr.indeterminateOperation(intent.source.fileURL, .namespaceChanged)
        }
        let cleanup: (WorkspaceTrashRecoveryContext) -> WorkspaceTrashRecoveryContext = {
            var copy = $0; copy.data.reason = item.reason; copy.data.recoveryRelativePath = nil
            copy.data.cleanupState = self.trashRecordCleanupState(item.stagingCleanupState); return copy
        }
        try ensureMutationRecoveryTextDurableOrFallback(
            .trash(intent), onFallback: { self.installWorkspaceTrashCleanupRecovery(cleanup(intent)) },
            indeterminateURL: intent.source.fileURL, indeterminateFailure: item.reason
        )
        let verified: WorkspaceTrashRecoveryContext
        do {
            verified = try resolveWorkspaceTrashAuthorities(intent)
            guard isTrashSourceSoleLocation(verified) else { throw MutErr.indeterminateOperation(
                intent.source.fileURL,
                item.reason
            ) }
        } catch { installWorkspaceTrashRecovery(
            cleanup(intent),
            reason: item.reason,
            cleanupState: item.stagingCleanupState
        ); throw error }
        finishWorkspaceMutationTextRecoveryAfterNotTrashed(records)
        try finalizeAndRemoveMutationRecovery(
            id: intent.id, verifiedRecovery: .trash(verified),
            onCleanupFailure: { self.installWorkspaceTrashCleanupRecovery(cleanup(verified)) },
            indeterminateURL: intent.source.fileURL, indeterminateFailure: item.reason
        )
        throw MutErr.operationFailed(item.reason, intent.source.fileURL)
    }

    private func finishTrashed(
        _ item: WorkspaceTrashedItem, records: [WorkspaceTrashSessionRecord], intent: WorkspaceTrashRecoveryContext
    ) throws {
        let installFallback: () -> Void = {
            self.installWorkspaceTrashRecovery(
                intent, reason: .namespaceChanged, reportedTrashURL: item.trashURL,
                cleanupState: item.stagingCleanupState
            )
        }
        guard item.source == intent.source, item.expectation == intent.data.expectation.runtimeValue else {
            installFallback(); throw MutErr.indeterminateOperation(intent.source.fileURL, .namespaceChanged)
        }
        recordWorkspaceTrashCleanupState(item.stagingCleanupState)
        let cleanup: (WorkspaceTrashRecoveryContext) -> WorkspaceTrashRecoveryContext = {
            var copy = $0; copy.data.reason = .namespaceChanged; copy.data.recoveryRelativePath = nil
            copy.data.cleanupState = self.trashRecordCleanupState(item.stagingCleanupState); return copy
        }
        try ensureMutationRecoveryTextDurableOrFallback(
            .trash(intent), onFallback: installFallback, indeterminateURL: item.trashURL,
            indeterminateFailure: .namespaceChanged
        )
        let committed: WorkspaceTrashRecoveryContext
        do {
            var terminal = intent; terminal.data.recoveryRelativePath = nil
            terminal.data.cleanupState = trashRecordCleanupState(item.stagingCleanupState)
            committed = try prepareWorkspaceTrashCommittedRecovery(terminal, reportedTrashURL: item.trashURL)
        } catch { installFallback(); throw MutErr.indeterminateOperation(item.trashURL, .namespaceChanged) }
        finishWorkspaceTrash(records)
        let verified: WorkspaceTrashRecoveryContext
        do {
            verified = try resolveWorkspaceTrashAuthorities(committed)
            guard provenReportedTrashLocation(verified) != nil else { throw MutErr.indeterminateOperation(
                item.trashURL,
                .namespaceChanged
            ) }
        } catch { installWorkspaceTrashCleanupRecovery(cleanup(committed)); throw error }
        try finalizeAndRemoveMutationRecovery(
            id: intent.id, verifiedRecovery: .trash(verified),
            onCleanupFailure: { self.installWorkspaceTrashCleanupRecovery(cleanup(verified)) },
            indeterminateURL: item.trashURL, indeterminateFailure: .namespaceChanged
        )
    }

    private func prepareTrashMutationIntent(
        source: FSLocation, exp: ItemExp, srcParent: ItemExp, staging: FSLocation,
        records: [WorkspaceTrashSessionRecord]
    ) throws -> WorkspaceTrashRecoveryContext {
        installWorkspaceMutationTextRecovery(for: records.map { ($0.session, $0.oldURL) }, reason: .trash)
        do {
            try persistWorkspaceMutationTextRecovery(for: records.map(\.session))
            let srcParentExp = srcParent.recordExpectation
            return try prepareWorkspaceTrashRecoveryIntent(.init(
                id: UUID(), source: source,
                data: .init(
                    sourceRelativePath: source.relativePath, expectation: exp.recordExpectation,
                    sourceParentExpectation: srcParentExp, sourceParentAuthorityExpectation: srcParentExp,
                    reason: .namespaceChanged, recoveryRelativePath: staging.relativePath,
                    cleanupState: .removalIndeterminate(relativePath: staging.relativePath),
                    actualStagedExpectation: nil, actualStagedEntryRecoveryRelativePath: nil
                ),
                records: records, remainingSessionIDs: Set(records.map { ObjectIdentifier($0.session) })
            ))
        } catch { finishWorkspaceMutationTextRecoveryAfterNotTrashed(records); throw error }
    }

    private func proveRelocationPhase(_ ctx: WorkspaceRelocationRecoveryContext) throws
        -> WorkspaceRelocationRecoveryContext
    {
        let resolved = try resolveRelocationContext(ctx)
        guard isRelocationPhaseProven(resolved) else { throw MutErr.indeterminateOperation(
            ctx.destination.fileURL,
            ctx.data.reason
        ) }
        return resolved
    }

    func withWorkspaceNamespaceMutation<T>(
        _ sessions: [DocumentSession], allowingExistingRecovery: Bool = false,
        onEnd: () -> Void = {}, body: () throws -> T
    ) throws -> T {
        try beginWorkspaceNamespaceMutation(sessions, allowingExistingRecovery: allowingExistingRecovery)
        defer { endWorkspaceNamespaceMutation(sessions); onEnd(); drainWorkspaceMutationRefreshIfNeeded() }
        return try body()
    }

    func beginWorkspaceNamespaceMutation(_ sessions: [DocumentSession], allowingExistingRecovery: Bool = false) throws {
        try validateWorkspaceMutationRecoveryStoresLoaded()
        if !allowingExistingRecovery,
           let rec = nextWorkspaceMutationRecovery() { throw MutErr.indeterminateSession(rec.sourceURL) }
        guard registry.workspaceMutationNamespaceDepth == 0 else { throw MutErr.operationAlreadyInProgress }
        guard workspaceRootContext.workspaceImageAssetInsertionCount == 0 else { throw MutErr.imageInsertionInProgress }
        registry.workspaceMutationNamespaceDepth = 1
        workspaceRootContext.workspaceMutationRefreshPending = true
        workspaceRootContext.workspaceMutationExternalRefreshPending = false
        workspaceRootContext.workspaceMutationRefreshRootAuthority = workspaceRootContext.workspaceSearchRootAuthority
        _ = advanceWorkspaceGeneration()
        workspaceRootContext.workspaceReloadTask?.cancel(); workspaceRootContext.workspaceReloadTask = nil
        for facade in sharedWorkspaceFacades {
            facade.windowState.completionWorkspaceTask?.cancel(); facade.windowState.completionWorkspaceTask = nil
        }
        var seen: Set<ObjectIdentifier> = []
        for session in sessions where seen.insert(ObjectIdentifier(session)).inserted {
            let id = ObjectIdentifier(session)
            registry.setMutationWriteFence(true, for: id); cancelAutosave(for: session)
            registry.cancelExternalDiskInspectionTask(for: id); supersedeExternalResolutionRead(for: session)
            _ = advanceSessionLifecycle(for: session); _ = advanceExternalDiskEventGeneration(for: session)
        }
    }

    func endWorkspaceNamespaceMutation(_: [DocumentSession]) {
        precondition(registry.workspaceMutationNamespaceDepth == 1)
        registry.clearAllMutationWriteFences(); registry.workspaceMutationNamespaceDepth = 0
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
        let inspect = workspaceRootContext.workspaceMutationExternalRefreshPending
        workspaceRootContext.workspaceMutationExternalRefreshPending = false
        let auth = workspaceRootContext.workspaceMutationRefreshRootAuthority
        workspaceRootContext.workspaceMutationRefreshRootAuthority = nil
        if let auth {
            refreshWorkspaceAfterNamespaceMutation(using: auth, inspectManagedSessions: inspect)
        } else { refreshWorkspaceAfterFileSystemChange() }
    }
}
