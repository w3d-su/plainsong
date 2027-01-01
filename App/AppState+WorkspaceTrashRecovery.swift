import Foundation
import WorkspaceKit

@MainActor
extension AppState {
    /// Captures the exact original source slot plus a supplementary expected-item bookmark and
    /// persists both in one pending-phase journal before Trash can move the item to staging.
    /// The parent-entry authority, not the item bookmark alone, authorizes any later automatic
    /// restoration to the source spelling.
    func prepareWorkspaceTrashRecoveryIntent(
        _ installedContext: WorkspaceTrashRecoveryContext
    ) throws -> WorkspaceTrashRecoveryContext {
        let srcParent = try captureWorkspaceMutationParentAuthority(
            for: installedContext.source, expecting: installedContext.sourceParentExpectation
        )
        let expectedItem = try captureWorkspaceMutationItemBookmarkAuthority(
            at: installedContext.source.fileURL, expecting: installedContext.expectation
        )
        var context = installedContext
        context.sourceParentBookmarkData = srcParent.bookmarkData
        context.sourceParentDisplayURL = srcParent.displayURL
        context.sourceLeafName = srcParent.location.relativePath
        context.sourceParentAuthorityExpectation = installedContext.sourceParentExpectation
        context.sourceParentAuthorityLocation = srcParent.location
        context.expectedItemBookmarkData = expectedItem.bookmarkData
        context.expectedItemDisplayURL = expectedItem.displayURL
        context.expectedItemAuthorityLocation = expectedItem.location
        context.sessionCommitState = .pending
        try persistWorkspaceMutationRecoveryIntent(.trash(context))
        return context
    }

    /// Persists the post-recycler phase before App/session state is committed. A reported URL
    /// is never accepted as authority on its own: the journal advances only after the returned
    /// bookmark resolves back to the exact trashed item identity.
    func prepareWorkspaceTrashCommittedRecovery(
        _ installedContext: WorkspaceTrashRecoveryContext, reportedTrashURL: URL
    ) throws -> WorkspaceTrashRecoveryContext {
        let auth = try captureWorkspaceMutationItemBookmarkAuthority(
            at: reportedTrashURL, expecting: installedContext.expectation
        )
        var context = installedContext
        context.reportedTrashURL = auth.displayURL
        context.reportedTrashBookmarkData = auth.bookmarkData
        context.reportedTrashAuthorityLocation = auth.location
        context.sessionCommitState = .committed
        try persistWorkspaceMutationRecoveryUpdate(.trash(context))
        return context
    }

    /// Re-resolves every durable Trash authority for each reconciliation attempt. Persisted
    /// bookmark bytes remain visible when resolution fails, while the corresponding runtime
    /// location is cleared so callers can distinguish an unavailable authority from a legacy
    /// journal that never captured one.
    func resolveWorkspaceTrashAuthorities(
        _ installedContext: WorkspaceTrashRecoveryContext
    ) throws -> WorkspaceTrashRecoveryContext {
        guard let record = registry.workspaceMutationOperationRecoveryRecords[installedContext.id],
              case .trash = record.payload
        else {
            var unavailable = installedContext
            unavailable.sourceParentAuthorityLocation = nil
            unavailable.expectedItemAuthorityLocation = nil
            unavailable.reportedTrashAuthorityLocation = nil
            unavailable.sessionCommitState = .unknown
            registry.workspaceMutationRecoveries[unavailable.id] = .trash(unavailable)
            return unavailable
        }
        let restored = restoreRecordBookmarkLocators(record)
        if restored.didUpdate {
            try registry.workspaceMutationOperationRecoveryStore.upsert(restored.record)
            registry.workspaceMutationOperationRecoveryRecords[restored.record.id] = restored.record
        }
        guard case let .trash(durable) = restored.record.payload else {
            throw WorkspaceMutationOperationRecoveryError.invalidRecord(installedContext.source.fileURL)
        }
        var updated = installedContext
        updated.sourceParentBookmarkData = durable.sourceParentBookmarkData
        updated.sourceParentDisplayURL = durable.sourceParentDisplayURL
        updated.sourceLeafName = durable.sourceLeafName
        updated.sourceParentAuthorityExpectation = durable.sourceLocatorParentExpectation.runtimeValue
        updated.sourceParentAuthorityLocation = restored.authorities.trashSourceParentLocation
        updated.expectedItemBookmarkData = durable.expectedItemBookmarkData
        updated.expectedItemDisplayURL = durable.expectedItemDisplayURL
        updated.expectedItemAuthorityLocation = restored.authorities.trashExpectedItemLocation
        updated.reportedTrashURL = durable.reportedTrashURL
        updated.reportedTrashBookmarkData = durable.reportedTrashBookmarkData
        updated.reportedTrashAuthorityLocation = restored.authorities.reportedTrashLocation
        updated.sessionCommitState = switch durable.sessionCommitPhase {
        case nil: .unknown
        case .pendingSessionCommit?: .pending
        case .committedCleanup?: .committed
        }
        registry.workspaceMutationRecoveries[updated.id] = .trash(updated)
        return updated
    }

    func installWorkspaceTrashRecovery(
        _ installedContext: WorkspaceTrashRecoveryContext, reason: WorkspaceItemMutationFailure,
        reportedTrashURL: URL? = nil, cleanupState: WorkspaceTrashStagingCleanupState
    ) {
        installWorkspaceTrashRecovery(installedContext, outcome: WorkspaceIndeterminateItemTrash(
            source: installedContext.source, expectation: installedContext.expectation,
            reason: reason, recoveryLocation: nil, reportedTrashURL: reportedTrashURL, stagingCleanupState: cleanupState
        ))
    }

    func installWorkspaceTrashRecovery(
        _ installedContext: WorkspaceTrashRecoveryContext, outcome: WorkspaceIndeterminateItemTrash
    ) {
        var context = installedContext
        context.reason = outcome.reason
        context.recoveryLocation = outcome.recoveryLocation
        context.reportedTrashURL = outcome.reportedTrashURL
        context.cleanupState = outcome.stagingCleanupState
        context.actualStagedExpectation = outcome.actualStagedExpectation
        if let actual = outcome.actualStagedExpectation {
            context.actualStagedEntryRecoveryLocation = actual == context.expectation ? nil : context.source
        }
        persistAndQuarantineTrashRecovery(context)
    }

    func installWorkspaceTrashCleanupRecovery(_ context: WorkspaceTrashRecoveryContext) {
        var cleanup = context
        cleanup.records = []
        cleanup.remainingSessionIDs = []
        cleanup = captureReportedTrashAuthorityIfPossible(cleanup)
        do { try persistAndInstallWorkspaceMutationRecovery(.trash(cleanup)) } catch {
            registry.workspaceMutationRecoveries[cleanup.id] = .trash(cleanup)
            present(error, title: "Workspace Recovery Cleanup Needs Attention")
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func installWorkspaceTrashRecovery(
        outcome: WorkspaceIndeterminateItemTrash, sourceParentExpectation: WorkspaceItemMutationExpectation,
        records: [WorkspaceTrashSessionRecord]
    ) {
        installWorkspaceMutationTextRecovery(for: records, reason: .indeterminateMutation)
        let context = WorkspaceTrashRecoveryContext(
            id: UUID(), source: outcome.source, expectation: outcome.expectation,
            sourceParentExpectation: sourceParentExpectation, sessionCommitState: .unknown,
            reason: outcome.reason, recoveryLocation: outcome.recoveryLocation,
            reportedTrashURL: outcome.reportedTrashURL, reportedTrashBookmarkData: nil,
            reportedTrashAuthorityLocation: nil, cleanupState: outcome.stagingCleanupState,
            actualStagedExpectation: outcome.actualStagedExpectation,
            actualStagedEntryRecoveryLocation: outcome.actualStagedExpectation == nil ? nil : outcome.source,
            records: records, remainingSessionIDs: Set(records.map { ObjectIdentifier($0.session) })
        )
        persistAndQuarantineTrashRecovery(context)
        do { try persistWorkspaceMutationTextRecovery(for: records.map(\.session)) } catch { present(
            error,
            title: "Could Not Preserve Recovery Copy"
        ) }
    }

    func reconcileWorkspaceTrash(_ installedContext: WorkspaceTrashRecoveryContext) throws
        -> WorkspaceReconciliationResult
    {
        let context = try reconcileUnexpectedTrashStagingEntryIfNeeded(
            resolveWorkspaceTrashAuthorities(installedContext)
        )
        let records = context.records.filter { context.remainingSessionIDs.contains(ObjectIdentifier($0.session)) }
        if workspaceTrashSourceIsSoleExpectedLocation(context) {
            var prepared: [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority] = [:]
            for record in records {
                prepared[ObjectIdentifier(record.session)] = try prepareEditorImageAssetDocumentAuthority(
                    at: record.oldLocation, expecting: record.identity
                )
            }
            guard workspaceTrashSourceIsSoleExpectedLocation(context) else {
                throw WorkspaceMutationError.indeterminateOperation(context.source.fileURL, context.reason)
            }
            for record in records {
                let id = ObjectIdentifier(record.session)
                if let auth = prepared[id] { registry.table[session: id].imageAssetAuthority = .init(auth) }
            }
            try releaseWorkspaceMutationRecovery(id: context.id)
            clearResolvedWorkspaceMutationTextRecovery(for: records.map(\.session))
            removeEmptiedWorkspaceTrashStaging(context)
            return .trashRestored(records)
        }
        if try restoreWorkspaceTrashRecoveryLocationIfPossible(context) { return try reconcileWorkspaceTrash(context) }
        if provenReportedTrashLocation(context) != nil {
            try releaseWorkspaceMutationRecovery(id: context.id)
            finishWorkspaceTrash(records)
            removeEmptiedWorkspaceTrashStaging(context)
            return .trashFinished(records)
        }
        throw WorkspaceMutationError.indeterminateOperation(context.source.fileURL, context.reason)
    }

    func workspaceTrashSourceIsSoleExpectedLocation(_ context: WorkspaceTrashRecoveryContext) -> Bool {
        guard context.sessionCommitState == .pending,
              context.sourceParentBookmarkData != nil, let sourceAuth = context.sourceParentAuthorityLocation,
              context.expectedItemBookmarkData != nil, !context.expectedItemAuthorityIsUnresolved,
              let expectedItemAuth = context.expectedItemAuthorityLocation,
              workspaceMutationExactEntryAddressMatches(sourceAuth, context.source),
              workspaceMutationExactEntryAddressMatches(expectedItemAuth, context.source),
              context.actualStagedExpectation == nil || context.actualStagedExpectation == context.expectation,
              context.reportedTrashBookmarkData == nil || context.reportedTrashAuthorityLocation != nil
        else { return false }
        let cleared = [
            context.recoveryLocation, context.stagingCleanupLocation,
            context.actualStagedEntryRecoveryLocation, context.reportedTrashAuthorityLocation,
        ].compactMap(\.self)
        return verifyTrashLocationsTwice(
            expected: [
                (context.source, context.sourceParentExpectation),
                (sourceAuth, context.sourceParentAuthorityExpectation),
                (expectedItemAuth, nil),
            ],
            matchingTarget: context.source, cleared: cleared.map { ($0, nil) }, expectation: context.expectation
        )
    }

    func provenReportedTrashLocation(_ context: WorkspaceTrashRecoveryContext) -> WorkspaceFileSystemLocation? {
        guard context.sessionCommitState == .committed,
              context.sourceParentBookmarkData != nil, let sourceAuth = context.sourceParentAuthorityLocation,
              context.expectedItemBookmarkData != nil, !context.expectedItemAuthorityIsUnresolved,
              let expectedItemAuth = context.expectedItemAuthorityLocation,
              context.reportedTrashBookmarkData != nil, let reported = context.reportedTrashAuthorityLocation,
              workspaceMutationExactEntryAddressMatches(expectedItemAuth, reported)
        else { return nil }
        let cleared: [(WorkspaceFileSystemLocation, WorkspaceItemMutationExpectation?)] =
            [(context.source, nil), (sourceAuth, context.sourceParentAuthorityExpectation)]
                + [context.recoveryLocation, context.stagingCleanupLocation, context.actualStagedEntryRecoveryLocation]
                .compactMap(\.self).map { ($0, nil) }
        return verifyTrashLocationsTwice(
            expected: [(reported, nil), (expectedItemAuth, nil)],
            matchingTarget: reported, cleared: cleared, expectation: context.expectation
        ) ? reported : nil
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
        for staged in [context.stagingCleanupLocation, context.recoveryLocation].compactMap(\.self)
            where staged != context.source && visited.insert(staged).inserted
            && WorkspaceAnchoredItemTrasher.stagingDirectory(containing: staged) != nil
        {
            let cleanupState = WorkspaceAnchoredItemTrasher.removeEmptyStagingDirectory(containing: staged)
            if cleanupState == .removed { forgetWorkspaceTrashCleanupNotices(stagedAt: staged) }
            recordWorkspaceTrashCleanupState(cleanupState)
        }
    }

    func captureReportedTrashAuthorityIfPossible(
        _ installedContext: WorkspaceTrashRecoveryContext
    ) -> WorkspaceTrashRecoveryContext {
        var context = installedContext
        guard let url = context.reportedTrashURL,
              let auth = try? captureWorkspaceMutationItemBookmarkAuthority(at: url, expecting: context.expectation)
        else {
            context.reportedTrashBookmarkData = nil
            context.reportedTrashAuthorityLocation = nil
            return context
        }
        context.reportedTrashURL = auth.displayURL
        context.reportedTrashBookmarkData = auth.bookmarkData
        context.reportedTrashAuthorityLocation = auth.location
        return context
    }

    func reconcileWorkspaceTrashRecoveryRelocationOutcome(
        _ outcome: WorkspaceItemMutationOutcome<Void>,
        context: WorkspaceTrashRecoveryContext, recoveryLocation: WorkspaceFileSystemLocation
    ) throws -> Bool {
        let resolved = try resolveWorkspaceTrashAuthorities(context)
        if workspaceTrashSourceIsSoleExpectedLocation(resolved) { return true }
        switch outcome {
        case .movedAndDurable:
            throw WorkspaceMutationError.indeterminateOperation(resolved.source.fileURL, resolved.reason)
        case let .movedButIndeterminate(indeterminate):
            if let actual = indeterminate.actualMovedExpectation, actual != resolved.expectation {
                var updated = resolved
                updated.actualStagedExpectation = actual
                updated.actualStagedEntryRecoveryLocation = recoveryLocation
                try persistWorkspaceMutationRecoveryUpdate(.trash(updated))
            }
            throw WorkspaceMutationError.indeterminateOperation(resolved.source.fileURL, indeterminate.reason)
        case let .notMoved(reason):
            throw WorkspaceMutationError.indeterminateOperation(resolved.source.fileURL, reason)
        }
    }

    private func persistAndQuarantineTrashRecovery(_ initial: WorkspaceTrashRecoveryContext) {
        let context = captureReportedTrashAuthorityIfPossible(initial)
        do { try persistAndInstallWorkspaceMutationRecovery(.trash(context)) } catch {
            registry.workspaceMutationRecoveries[context.id] = .trash(context)
            present(error, title: "Could Not Preserve Workspace Recovery")
        }
        quarantineWorkspaceMutationSessions(recoveryID: context.id, sessions: context.records.map(\.session))
    }

    private func verifyTrashLocationsTwice(
        expected: [(WorkspaceFileSystemLocation, WorkspaceItemMutationExpectation?)],
        matchingTarget: WorkspaceFileSystemLocation,
        cleared: [(WorkspaceFileSystemLocation, WorkspaceItemMutationExpectation?)],
        expectation: WorkspaceItemMutationExpectation
    ) -> Bool {
        for _ in 0 ..< 2 {
            guard expected.allSatisfy({
                workspaceMutationExactExpectationState(at: $0.0, expecting: expectation, parentExpectation: $0.1) ==
                    .expected
            }), cleared.allSatisfy({ candidate, parentExp in
                workspaceMutationExactEntryAddressMatches(candidate, matchingTarget)
                    || relocationExpectationStateIsClear(workspaceMutationExactExpectationState(
                        at: candidate, expecting: expectation, parentExpectation: parentExp
                    ))
            }) else { return false }
        }
        return true
    }

    private func reconcileUnexpectedTrashStagingEntryIfNeeded(
        _ context: WorkspaceTrashRecoveryContext
    ) throws -> WorkspaceTrashRecoveryContext {
        let stagingLocation = context.stagingCleanupLocation ?? context.recoveryLocation
        guard let actual = context.actualStagedExpectation, actual != context.expectation,
              let stagingLocation, let target = context.actualStagedEntryRecoveryLocation
        else { return context }
        let other = target == context.source ? stagingLocation : context.source
        let otherClear = relocationExpectationStateIsClear(workspaceMutationExactExpectationState(
            at: other, expecting: actual,
            parentExpectation: other == context.source ? context.sourceParentExpectation : nil
        ))
        let targetExpected = workspaceMutationExactExpectationState(
            at: target, expecting: actual,
            parentExpectation: target == context.source ? context.sourceParentExpectation : nil
        ) == .expected
        guard targetExpected, otherClear else {
            throw WorkspaceMutationError.indeterminateOperation(stagingLocation.fileURL, context.reason)
        }
        var updated = context
        updated.actualStagedExpectation = nil
        updated.actualStagedEntryRecoveryLocation = nil
        try persistWorkspaceMutationRecoveryUpdate(.trash(updated))
        return updated
    }

    private func restoreWorkspaceTrashRecoveryLocationIfPossible(_ context: WorkspaceTrashRecoveryContext) throws
        -> Bool
    {
        guard context.sessionCommitState == .pending,
              let sourceAuth = context.sourceParentAuthorityLocation,
              context.sourceParentBookmarkData != nil, context.sourceLeafName != nil,
              workspaceMutationExactEntryAddressMatches(sourceAuth, context.source),
              !context.expectedItemAuthorityIsUnresolved,
              let expectedItem = context.expectedItemAuthorityLocation,
              let recoveryLocation = context.recoveryLocation,
              workspaceMutationExactEntryAddressMatches(expectedItem, recoveryLocation),
              workspaceMutationExactExpectationState(
                  at: expectedItem,
                  expecting: context.expectation,
                  parentExpectation: nil
              ) == .expected,
              workspaceMutationExactExpectationState(
                  at: context.source,
                  expecting: context.expectation,
                  parentExpectation: context.sourceParentExpectation
              ) == .missing,
              workspaceMutationExactExpectationState(
                  at: recoveryLocation,
                  expecting: context.expectation,
                  parentExpectation: nil
              ) == .expected
        else { return false }
        let recoveryParent = try WorkspaceNoFollowItemInspector.inspectParent(of: recoveryLocation)
        let retained = try WorkspaceAnchoredItemTrasher.retainedStagedEntryLocation(for: recoveryLocation)
        let outcome = WorkspaceAnchoredItemMutator.restoreIndeterminateRelocation(
            from: retained, to: context.source, expecting: context.expectation,
            sourceParentExpectation: recoveryParent, destinationParentExpectation: context.sourceParentExpectation
        )
        return try reconcileWorkspaceTrashRecoveryRelocationOutcome(
            outcome, context: context, recoveryLocation: recoveryLocation
        )
    }
}
