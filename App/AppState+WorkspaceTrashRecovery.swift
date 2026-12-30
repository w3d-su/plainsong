import Foundation
import WorkspaceKit

@MainActor extension AppState {
    func prepareWorkspaceTrashRecoveryIntent(
        _ installedContext: WorkspaceTrashRecoveryContext
    ) throws -> WorkspaceTrashRecoveryContext {
        let srcParent = try captureWorkspaceMutationParentAuthority(
            for: installedContext.source, expecting: installedContext.data.sourceParentExpectation.runtimeValue
        )
        let expectedItem = try captureWorkspaceMutationItemBookmarkAuthority(
            at: installedContext.source.fileURL, expecting: installedContext.data.expectation.runtimeValue
        )
        var ctx = installedContext; ctx.data.sourceParentBookmarkData = srcParent.bookmarkData
        ctx.data.sourceParentDisplayURL = srcParent.displayURL
        ctx.data.sourceLeafName = srcParent.location.relativePath
        ctx.data.sourceParentAuthorityExpectation = ctx.data.sourceParentExpectation
        ctx.locations[.trashSrcParent] = srcParent.location; ctx.locations[.trashItem] = expectedItem.location
        ctx.data.expectedItemBookmarkData = expectedItem.bookmarkData
        ctx.data.expectedItemDisplayURL = expectedItem.displayURL; ctx.data.sessionCommitPhase = .pendingSessionCommit
        try persistWorkspaceMutationRecoveryIntent(.trash(ctx)); return ctx
    }

    func prepareWorkspaceTrashCommittedRecovery(
        _ installedContext: WorkspaceTrashRecoveryContext, reportedTrashURL: URL
    ) throws -> WorkspaceTrashRecoveryContext {
        let auth = try captureWorkspaceMutationItemBookmarkAuthority(
            at: reportedTrashURL, expecting: installedContext.data.expectation.runtimeValue
        )
        var ctx = installedContext
        ctx.data.reportedTrashURL = auth.displayURL; ctx.data.reportedTrashBookmarkData = auth.bookmarkData
        ctx.locations[.reportedTrash] = auth.location; ctx.data.sessionCommitPhase = .committedCleanup
        try persistWorkspaceMutationRecoveryUpdate(.trash(ctx)); return ctx
    }

    func resolveWorkspaceTrashAuthorities(
        _ installedContext: WorkspaceTrashRecoveryContext
    ) throws -> WorkspaceTrashRecoveryContext {
        var ctx = installedContext
        if let restored = try restorePersistedOperationRecord(id: ctx.id),
           case let .trash(dur) = restored.record.payload
        {
            ctx.data.sourceParentBookmarkData = dur.sourceParentBookmarkData
            ctx.data.sourceParentDisplayURL = dur.sourceParentDisplayURL; ctx.data.sourceLeafName = dur.sourceLeafName
            ctx.data.sourceParentAuthorityExpectation = dur.sourceLocatorParentExpectation
            ctx.data.expectedItemBookmarkData = dur.expectedItemBookmarkData
            ctx.data.expectedItemDisplayURL = dur.expectedItemDisplayURL
            ctx.data.reportedTrashURL = dur.reportedTrashURL
            ctx.data.reportedTrashBookmarkData = dur.reportedTrashBookmarkData
            ctx.data.sessionCommitPhase = dur.sessionCommitPhase; ctx.locations = restored.authorities.locations
        } else { ctx.locations.removeAll(); ctx.data.sessionCommitPhase = nil }
        registry.workspaceMutationRecoveries[ctx.id] = .trash(ctx); return ctx
    }

    func installWorkspaceTrashRecovery(
        _ installedContext: WorkspaceTrashRecoveryContext, reason: WorkspaceItemMutationFailure,
        reportedTrashURL: URL? = nil, cleanupState: WorkspaceTrashStagingCleanupState
    ) {
        installWorkspaceTrashRecovery(installedContext, outcome: .init(
            source: installedContext.source, expectation: installedContext.data.expectation.runtimeValue,
            reason: reason, recoveryLocation: nil, reportedTrashURL: reportedTrashURL, stagingCleanupState: cleanupState
        ))
    }

    func installWorkspaceTrashRecovery(
        _ installedContext: WorkspaceTrashRecoveryContext, outcome: WorkspaceIndeterminateItemTrash
    ) {
        var ctx = installedContext
        ctx.data.reason = outcome.reason; ctx.data.recoveryRelativePath = outcome.recoveryLocation?.relativePath
        ctx.data.reportedTrashURL = outcome.reportedTrashURL
        ctx.data.cleanupState = trashRecordCleanupState(outcome.stagingCleanupState)
        ctx.data.actualStagedExpectation = outcome.actualStagedExpectation?.recordExpectation
        if let actual = outcome.actualStagedExpectation {
            ctx.data.actualStagedEntryRecoveryRelativePath =
                actual == ctx.data.expectation.runtimeValue ? nil : ctx.source.relativePath
        }
        persistAndQuarantineTrashRecovery(ctx)
    }

    func installWorkspaceTrashCleanupRecovery(_ ctx: WorkspaceTrashRecoveryContext) {
        var cleanup = ctx; cleanup.records = []; cleanup.remainingSessionIDs = []
        cleanup = captureReportedTrashAuthorityIfPossible(cleanup)
        persistAndInstallOrRetainRecovery(.trash(cleanup), failureTitle: "Workspace Recovery Cleanup Needs Attention")
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func installWorkspaceTrashRecovery(
        outcome: WorkspaceIndeterminateItemTrash, sourceParentExpectation: ItemExp,
        records: [WorkspaceTrashSessionRecord]
    ) {
        installWorkspaceMutationTextRecovery(for: records.map { ($0.session, $0.oldURL) },
                                             reason: .indeterminateMutation)
        let srcParentExp = sourceParentExpectation.recordExpectation
        let actualPath = outcome.actualStagedExpectation == nil ? nil : outcome.source.relativePath
        persistAndQuarantineTrashRecovery(.init(
            id: UUID(), source: outcome.source,
            data: .init(sourceRelativePath: outcome.source.relativePath,
                        expectation: outcome.expectation.recordExpectation, sourceParentExpectation: srcParentExp,
                        sourceParentAuthorityExpectation: srcParentExp, reason: outcome.reason,
                        recoveryRelativePath: outcome.recoveryLocation?.relativePath,
                        reportedTrashURL: outcome.reportedTrashURL, reportedTrashBookmarkData: nil,
                        cleanupState: trashRecordCleanupState(outcome.stagingCleanupState),
                        actualStagedExpectation: outcome.actualStagedExpectation?.recordExpectation,
                        actualStagedEntryRecoveryRelativePath: actualPath),
            records: records, remainingSessionIDs: Set(records.map { ObjectIdentifier($0.session) })
        ))
        presentError(title: "Could Not Preserve Recovery Copy") {
            try persistWorkspaceMutationTextRecovery(for: records.map(\.session))
        }
    }

    func reconcileWorkspaceTrash(
        _ installedContext: WorkspaceTrashRecoveryContext
    ) throws -> WorkspaceReconciliationResult {
        let ctx = try reconcileUnexpectedTrashStaging(resolveWorkspaceTrashAuthorities(installedContext))
        let records = ctx.records.filter { ctx.remainingSessionIDs.contains(ObjectIdentifier($0.session)) }
        if isTrashSourceSoleLocation(ctx) {
            let prepared = try prepareRecoveredSessionImageAuthorities(
                for: records.map { .init(session: $0.session, location: $0.oldLocation, identity: $0.identity) }
            )
            guard isTrashSourceSoleLocation(ctx) else {
                throw MutErr.indeterminateOperation(ctx.source.fileURL, ctx.data.reason)
            }
            try finalizeRecoveredSessionAuthorities(prepared, recoveryID: ctx.id, sessions: records.map(\.session))
            removeEmptiedWorkspaceTrashStaging(ctx); return .trashRestored(records)
        }
        if try restoreTrashRecoveryLocationIfPossible(ctx) { return try reconcileWorkspaceTrash(ctx) }
        if provenReportedTrashLocation(ctx) != nil {
            try releaseWorkspaceMutationRecovery(id: ctx.id); finishWorkspaceTrash(records)
            removeEmptiedWorkspaceTrashStaging(ctx); return .trashFinished(records)
        }
        throw MutErr.indeterminateOperation(ctx.source.fileURL, ctx.data.reason)
    }

    private func trashCommonAuthorities(
        _ ctx: WorkspaceTrashRecoveryContext, phase: WorkspaceMutationSessionCommitState
    ) -> (sourceAuth: FSLocation, itemAuth: FSLocation)? {
        guard ctx.sessionCommitState == phase,
              ctx.data.sourceParentBookmarkData != nil, let src = ctx.locations[.trashSrcParent],
              ctx.data.expectedItemBookmarkData != nil, let item = ctx.locations[.trashItem] else { return nil }
        return (src, item)
    }

    func isTrashSourceSoleLocation(_ ctx: WorkspaceTrashRecoveryContext) -> Bool {
        guard let (sourceAuth, itemAuth) = trashCommonAuthorities(ctx, phase: .pending),
              mutationEntryAddressMatches(sourceAuth, ctx.source), mutationEntryAddressMatches(itemAuth, ctx.source),
              ctx.data.actualStagedExpectation == nil || ctx.data.actualStagedExpectation == ctx.data.expectation,
              !(ctx.data.reportedTrashBookmarkData != nil && ctx.locations[.reportedTrash] == nil) else { return false }
        let cleared = [ctx.recoveryLocation, ctx.stagingCleanupLocation, ctx.actualStagedEntryLocation,
                       ctx.locations[.reportedTrash]].compactMap(\.self).map { ($0, nil as ItemExp?) }
        return verifyTrashTwice(
            expected: [
                (ctx.source, ctx.data.sourceParentExpectation.runtimeValue),
                (sourceAuth, ctx.data.sourceLocatorParentExpectation.runtimeValue),
                (itemAuth, nil),
            ],
            matchingTarget: ctx.source, cleared: cleared, expectation: ctx.data.expectation.runtimeValue
        )
    }

    func provenReportedTrashLocation(_ ctx: WorkspaceTrashRecoveryContext) -> FSLocation? {
        guard let (sourceAuth, itemAuth) = trashCommonAuthorities(ctx, phase: .committed),
              ctx.data.reportedTrashBookmarkData != nil, let reported = ctx.locations[.reportedTrash],
              mutationEntryAddressMatches(itemAuth, reported) else { return nil }
        let cleared: [(FSLocation, ItemExp?)] =
            [(ctx.source, nil), (sourceAuth, ctx.data.sourceLocatorParentExpectation.runtimeValue)]
                + [ctx.recoveryLocation, ctx.stagingCleanupLocation, ctx.actualStagedEntryLocation]
                .compactMap(\.self).map { ($0, nil) }
        return verifyTrashTwice(expected: [(reported, nil), (itemAuth, nil)], matchingTarget: reported,
                                cleared: cleared, expectation: ctx.data.expectation.runtimeValue) ? reported : nil
    }

    func removeEmptiedWorkspaceTrashStaging(_ ctx: WorkspaceTrashRecoveryContext) {
        var visited: Set<FSLocation> = []
        for staged in [ctx.stagingCleanupLocation, ctx.recoveryLocation].compactMap(\.self)
            where staged != ctx.source && visited.insert(staged).inserted
            && WorkspaceAnchoredItemTrasher.stagingDirectory(containing: staged) != nil
        {
            let state = WorkspaceAnchoredItemTrasher.removeEmptyStagingDirectory(containing: staged)
            if state == .removed {
                let dir = WorkspaceAnchoredItemTrasher.stagingDirectory(containing: staged) ?? staged
                let ids = Set(registry.workspaceTrashCleanupNotices.filter {
                    (WorkspaceAnchoredItemTrasher.stagingDirectory(containing: $0.stagingLocation)
                        ?? $0.stagingLocation) == dir
                }.map(\.id))
                if !ids.isEmpty {
                    registry.workspaceTrashCleanupNotices.removeAll { ids.contains($0.id) }
                    ids.forEach { KeyWindowRouter.shared.routeNotice($0, owner: nil) }
                }
            }
            recordWorkspaceTrashCleanupState(state)
        }
    }

    func captureReportedTrashAuthorityIfPossible(
        _ installedContext: WorkspaceTrashRecoveryContext
    ) -> WorkspaceTrashRecoveryContext {
        var ctx = installedContext
        guard let url = ctx.data.reportedTrashURL,
              let auth = try? captureWorkspaceMutationItemBookmarkAuthority(
                  at: url, expecting: ctx.data.expectation.runtimeValue
              ) else { ctx.data.reportedTrashBookmarkData = nil; ctx.locations[.reportedTrash] = nil; return ctx }
        ctx.data.reportedTrashURL = auth.displayURL; ctx.data.reportedTrashBookmarkData = auth.bookmarkData
        ctx.locations[.reportedTrash] = auth.location; return ctx
    }

    func reconcileWorkspaceTrashRecoveryRelocationOutcome(
        _ outcome: WorkspaceItemMutationOutcome<Void>, context: WorkspaceTrashRecoveryContext,
        recoveryLocation: FSLocation
    ) throws -> Bool {
        let resolved = try resolveWorkspaceTrashAuthorities(context)
        if isTrashSourceSoleLocation(resolved) { return true }
        switch outcome {
        case .movedAndDurable: throw MutErr.indeterminateOperation(resolved.source.fileURL, resolved.data.reason)
        case let .movedButIndeterminate(ind):
            if let actual = ind.actualMovedExpectation, actual != resolved.data.expectation.runtimeValue {
                var updated = resolved; updated.data.actualStagedExpectation = actual.recordExpectation
                updated.data.actualStagedEntryRecoveryRelativePath = recoveryLocation.relativePath
                try persistWorkspaceMutationRecoveryUpdate(.trash(updated))
            }
            throw MutErr.indeterminateOperation(resolved.source.fileURL, ind.reason)
        case let .notMoved(reason): throw MutErr.indeterminateOperation(resolved.source.fileURL, reason)
        }
    }

    func trashRecordCleanupState(_ state: WorkspaceTrashStagingCleanupState) -> OpRecord.TrashCleanupState {
        switch state {
        case .notCreated: .notCreated
        case let .removalIndeterminate(loc): .removalIndeterminate(relativePath: loc.relativePath)
        case .removed: .removed
        }
    }

    private func persistAndQuarantineTrashRecovery(_ initial: WorkspaceTrashRecoveryContext) {
        let ctx = captureReportedTrashAuthorityIfPossible(initial)
        persistAndInstallOrRetainRecovery(.trash(ctx), failureTitle: "Could Not Preserve Workspace Recovery")
        quarantineWorkspaceMutationSessions(recoveryID: ctx.id, sessions: ctx.records.map(\.session))
    }

    private func verifyTrashTwice(
        expected: [(FSLocation, ItemExp?)], matchingTarget: FSLocation, cleared: [(FSLocation, ItemExp?)],
        expectation: ItemExp
    ) -> Bool {
        mutationProvenTwice {
            expected
                .allSatisfy { mutationExpectationState(at: $0.0, expecting: expectation, parent: $0.1) == .expected }
                && cleared.allSatisfy { loc, parentExp in
                    mutationEntryAddressMatches(loc, matchingTarget)
                        || mutationLocationClear(mutationExpectationState(at: loc, expecting: expectation,
                                                                          parent: parentExp))
                }
        }
    }

    private func reconcileUnexpectedTrashStaging(
        _ ctx: WorkspaceTrashRecoveryContext
    ) throws -> WorkspaceTrashRecoveryContext {
        let staging = ctx.stagingCleanupLocation ?? ctx.recoveryLocation
        guard let actual = ctx.data.actualStagedExpectation?.runtimeValue, actual != ctx.data.expectation.runtimeValue,
              let staging, let target = ctx.actualStagedEntryLocation else { return ctx }
        let other = target == ctx.source ? staging : ctx.source
        let srcParent = ctx.data.sourceParentExpectation.runtimeValue
        try verifyUnexpectedMutationEntryRestored(expected: (target, target == ctx.source ? srcParent : nil),
                                                  cleared: (other, other == ctx.source ? srcParent : nil),
                                                  actual: actual, failureURL: staging.fileURL,
                                                  reason: ctx.data.reason)
        var updated = ctx; updated.data.actualStagedExpectation = nil
        updated.data.actualStagedEntryRecoveryRelativePath = nil
        try persistWorkspaceMutationRecoveryUpdate(.trash(updated)); return updated
    }

    private func restoreTrashRecoveryLocationIfPossible(_ ctx: WorkspaceTrashRecoveryContext) throws -> Bool {
        let exp = ctx.data.expectation.runtimeValue, srcParent = ctx.data.sourceParentExpectation.runtimeValue
        guard let (sourceAuth, expectedItem) = trashCommonAuthorities(ctx, phase: .pending),
              ctx.data.sourceLeafName != nil, mutationEntryAddressMatches(sourceAuth, ctx.source),
              let recoveryLoc = ctx.recoveryLocation, mutationEntryAddressMatches(expectedItem, recoveryLoc),
              mutationExpectationState(at: expectedItem, expecting: exp) == .expected,
              mutationExpectationState(at: ctx.source, expecting: exp, parent: srcParent) == .missing,
              mutationExpectationState(at: recoveryLoc, expecting: exp) == .expected else { return false }
        let recoveryParent = try WorkspaceNoFollowItemInspector.inspectParent(of: recoveryLoc)
        let retained = try WorkspaceAnchoredItemTrasher.retainedStagedEntryLocation(for: recoveryLoc)
        let outcome = WorkspaceAnchoredItemMutator.restoreIndeterminateRelocation(
            from: retained, to: ctx.source, expecting: exp,
            sourceParentExpectation: recoveryParent, destinationParentExpectation: srcParent
        )
        return try reconcileWorkspaceTrashRecoveryRelocationOutcome(outcome, context: ctx,
                                                                    recoveryLocation: recoveryLoc)
    }
}
