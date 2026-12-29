import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

private struct RelocationCommitSpec {
    let fallback: () -> Void, plan: AppState.WorkspaceRelocationPlan
    let prepared: AppState.PreparedWorkspaceRelocationCommit
}

private struct TrashPhaseSpec {
    let source: FSLocation, exp: ItemExp, url: URL, reason: WorkspaceItemMutationFailure
    let cleanupState: WorkspaceTrashStagingCleanupState, trashedURL: URL?
}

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
        else {
            throw MutErr.unexpectedDestination(relocation.destination.fileURL)
        }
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
        case let .notMoved(failure):
            try finishRelocationPhase(
                intent: recoveryIntent, url: plan.source.fileURL, failure: failure, commit: nil
            )
            clearResolvedWorkspaceMutationTextRecovery(for: plan.records.map(\.session))
            throw MutErr.operationFailed(failure, plan.source.fileURL)
        case let .movedAndDurable(reloc, prepared):
            let fallback: () -> Void = {
                self.installWorkspaceRelocationRecovery(
                    recoveryIntent,
                    reason: .namespaceChanged,
                    actualMovedExpectation: nil
                )
            }
            guard reloc.source == plan.source, reloc.destination == plan.destination,
                  reloc.expectation == plan.expectation
            else {
                fallback(); throw MutErr.unexpectedDestination(reloc.destination.fileURL)
            }
            try finishRelocationPhase(
                intent: recoveryIntent, url: reloc.destination.fileURL, failure: .namespaceChanged,
                commit: .init(fallback: fallback, plan: plan, prepared: prepared)
            )
        case let .movedButIndeterminate(ind):
            installWorkspaceRelocationRecovery(
                recoveryIntent,
                reason: ind.reason,
                actualMovedExpectation: ind.actualMovedExpectation
            )
            throw MutErr.indeterminateOperation(ind.relocation.destination.fileURL, ind.reason)
        }
    }

    private func finishRelocationPhase(
        intent: WorkspaceRelocationRecoveryContext, url: URL, failure: WorkspaceItemMutationFailure,
        commit: RelocationCommitSpec?
    ) throws {
        let cleanup: (WorkspaceRelocationRecoveryContext) -> Void = {
            var copy = $0; copy.data.reason = failure; self.installWorkspaceRelocationCleanupRecovery(copy)
        }
        try ensureMutationRecoveryTextDurableOrFallback(
            .relocation(intent), onFallback: commit?.fallback ?? { cleanup(intent) },
            indeterminateURL: url, indeterminateFailure: failure
        )
        var target = intent
        if let commit {
            target.data.sessionCommitPhase = .committedCleanup
            do {
                try persistWorkspaceMutationRecoveryIntent(.relocation(target))
            } catch { commit.fallback(); throw MutErr.indeterminateOperation(url, failure) }
            commitWorkspaceSessionRelocations(
                commit.plan.records, relocatedSessionPolicy: commit.plan.relocatedSessionPolicy,
                preparedCommit: commit.prepared
            )
        }
        let verified: WorkspaceRelocationRecoveryContext
        do {
            verified = try resolveRelocationContext(target)
            guard isRelocationPhaseProven(verified) else { throw MutErr.indeterminateOperation(url, failure) }
        } catch { cleanup(target); throw MutErr.indeterminateOperation(url, failure) }
        if commit != nil {
            try ensureMutationRecoveryTextDurableOrFallback(
                .relocation(verified), onFallback: { cleanup(verified) },
                indeterminateURL: url, indeterminateFailure: failure
            )
        }
        try finalizeAndRemoveMutationRecovery(
            id: intent.id, verifiedRecovery: .relocation(verified), onCleanupFailure: { cleanup(verified) },
            indeterminateURL: url, indeterminateFailure: failure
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
            endWorkspaceNamespaceMutation(records.map(\.session))
            resumeWorkspaceTrashWork(records); drainWorkspaceMutationRefreshIfNeeded()
        }
        let intent = try prepareTrashMutationIntent(
            source: source, exp: exp, srcParent: srcP, staging: stagingPlan.stagingLocation, records: records
        )
        switch await registry.fileOperations.trash(
            source,
            expecting: exp,
            sourceParentExpectation: srcP,
            stagingPlan: stagingPlan
        ) {
        case let .notTrashed(item):
            try finishTrashPhase(
                .init(
                    source: item.source, exp: item.expectation, url: intent.source.fileURL,
                    reason: item.reason, cleanupState: item.stagingCleanupState, trashedURL: nil
                ),
                records: records, intent: intent
            )
            throw MutErr.operationFailed(item.reason, intent.source.fileURL)
        case let .trashed(item):
            try finishTrashPhase(
                .init(
                    source: item.source, exp: item.expectation, url: item.trashURL,
                    reason: .namespaceChanged, cleanupState: item.stagingCleanupState, trashedURL: item.trashURL
                ),
                records: records, intent: intent
            )
        case let .trashStateIndeterminate(ind):
            recordWorkspaceTrashCleanupState(ind.stagingCleanupState); installWorkspaceTrashRecovery(
                intent,
                outcome: ind
            )
            throw MutErr.indeterminateOperation(ind.recoveryLocation?.fileURL ?? source.fileURL, ind.reason)
        }
    }

    private func finishTrashPhase(
        _ spec: TrashPhaseSpec, records: [WorkspaceTrashSessionRecord], intent: WorkspaceTrashRecoveryContext
    ) throws {
        let fallback: () -> Void = {
            self.installWorkspaceTrashRecovery(
                intent, reason: .namespaceChanged, reportedTrashURL: spec.trashedURL, cleanupState: spec.cleanupState
            )
        }
        if spec.trashedURL == nil { recordWorkspaceTrashCleanupState(spec.cleanupState) }
        guard spec.source == intent.source, spec.exp == intent.data.expectation.runtimeValue else {
            fallback(); throw MutErr.indeterminateOperation(intent.source.fileURL, .namespaceChanged)
        }
        if spec.trashedURL != nil { recordWorkspaceTrashCleanupState(spec.cleanupState) }
        let recordState = trashRecordCleanupState(spec.cleanupState)
        let cleanup: (WorkspaceTrashRecoveryContext) -> WorkspaceTrashRecoveryContext = {
            var copy = $0; copy.data.reason = spec.reason; copy.data.recoveryRelativePath = nil
            copy.data.cleanupState = recordState; return copy
        }
        try ensureMutationRecoveryTextDurableOrFallback(
            .trash(intent),
            onFallback: spec
                .trashedURL != nil ? fallback : { self.installWorkspaceTrashCleanupRecovery(cleanup(intent)) },
            indeterminateURL: spec.url, indeterminateFailure: spec.reason
        )
        let target: WorkspaceTrashRecoveryContext
        if let trashedURL = spec.trashedURL {
            do {
                var terminal = intent; terminal.data.recoveryRelativePath = nil; terminal.data
                    .cleanupState = recordState
                target = try prepareWorkspaceTrashCommittedRecovery(terminal, reportedTrashURL: trashedURL)
            } catch { fallback(); throw MutErr.indeterminateOperation(spec.url, spec.reason) }
            finishWorkspaceTrash(records)
        } else { target = intent }
        let verified: WorkspaceTrashRecoveryContext
        do {
            verified = try resolveWorkspaceTrashAuthorities(target)
            guard spec.trashedURL != nil ? provenReportedTrashLocation(verified) != nil
                : isTrashSourceSoleLocation(verified)
            else { throw MutErr.indeterminateOperation(spec.url, spec.reason) }
        } catch {
            if spec.trashedURL != nil { installWorkspaceTrashCleanupRecovery(cleanup(target)) } else {
                installWorkspaceTrashRecovery(cleanup(intent), reason: spec.reason, cleanupState: spec.cleanupState)
            }
            throw error
        }
        if spec.trashedURL == nil { finishWorkspaceMutationTextRecoveryAfterNotTrashed(records) }
        try finalizeAndRemoveMutationRecovery(
            id: intent.id, verifiedRecovery: .trash(verified),
            onCleanupFailure: { self.installWorkspaceTrashCleanupRecovery(cleanup(verified)) },
            indeterminateURL: spec.url, indeterminateFailure: spec.reason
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
        if !allowingExistingRecovery, let rec = nextWorkspaceMutationRecovery() {
            throw MutErr.indeterminateSession(rec.sourceURL)
        }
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
            guard let facade else { continue }
            context.workspaceMutationRefreshPending = false
            let inspect = context.workspaceMutationExternalRefreshPending
            context.workspaceMutationExternalRefreshPending = false
            let auth = context.workspaceMutationRefreshRootAuthority
            context.workspaceMutationRefreshRootAuthority = nil
            if let auth {
                facade.refreshWorkspaceAfterNamespaceMutation(using: auth, inspectManagedSessions: inspect)
            } else { facade.refreshWorkspaceAfterFileSystemChange() }
        }
    }
}
