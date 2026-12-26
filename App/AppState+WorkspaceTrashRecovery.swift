import Foundation
import WorkspaceKit

@MainActor
extension AppState {
    func prepareWorkspaceTrashRecoveryIntent(
        _ installedContext: WorkspaceTrashRecoveryContext
    ) throws -> WorkspaceTrashRecoveryContext {
        let srcParent = try captureWorkspaceMutationParentAuthority(
            for: installedContext.source,
            expecting: installedContext.sourceParentExpectation
        )
        let expectedItem = try captureWorkspaceMutationItemBookmarkAuthority(
            at: installedContext.source.fileURL,
            expecting: installedContext.expectation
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

    func prepareWorkspaceTrashExpectedItemRecoveryAuthority(
        _ installedContext: WorkspaceTrashRecoveryContext,
        at itemLocation: WorkspaceFileSystemLocation
    ) throws -> WorkspaceTrashRecoveryContext {
        let auth = try captureWorkspaceMutationItemBookmarkAuthority(
            at: itemLocation.fileURL,
            expecting: installedContext.expectation
        )
        var context = installedContext
        context.expectedItemBookmarkData = auth.bookmarkData
        context.expectedItemDisplayURL = auth.displayURL
        context.expectedItemAuthorityLocation = auth.location
        try persistWorkspaceMutationRecoveryUpdate(.trash(context))
        return context
    }

    func prepareWorkspaceTrashCommittedRecovery(
        _ installedContext: WorkspaceTrashRecoveryContext,
        reportedTrashURL: URL
    ) throws -> WorkspaceTrashRecoveryContext {
        let auth = try captureWorkspaceMutationItemBookmarkAuthority(
            at: reportedTrashURL,
            expecting: installedContext.expectation
        )
        var context = installedContext
        context.reportedTrashURL = auth.displayURL
        context.reportedTrashBookmarkData = auth.bookmarkData
        context.reportedTrashAuthorityLocation = auth.location
        context.sessionCommitState = .committed
        try persistWorkspaceMutationRecoveryUpdate(.trash(context))
        return context
    }

    func resolveWorkspaceTrashAuthorities(
        _ installedContext: WorkspaceTrashRecoveryContext
    ) throws -> WorkspaceTrashRecoveryContext {
        guard let record = workspaceMutationOperationRecoveryRecords[installedContext.id],
              case .trash = record.payload
        else {
            var unavailable = installedContext
            unavailable.sourceParentAuthorityLocation = nil
            unavailable.expectedItemAuthorityLocation = nil
            unavailable.reportedTrashAuthorityLocation = nil
            unavailable.sessionCommitState = .unknown
            workspaceMutationRecoveries[unavailable.id] = .trash(unavailable)
            return unavailable
        }
        let restored = restoreRecordBookmarkLocators(record)
        if restored.didUpdate {
            try workspaceMutationOperationRecoveryStore.upsert(restored.record)
            workspaceMutationOperationRecoveryRecords[restored.record.id] = restored.record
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
        workspaceMutationRecoveries[updated.id] = .trash(updated)
        return updated
    }

    func installWorkspaceTrashRecovery(
        _ installedContext: WorkspaceTrashRecoveryContext,
        reason: WorkspaceItemMutationFailure,
        reportedTrashURL: URL? = nil,
        cleanupState: WorkspaceTrashStagingCleanupState
    ) {
        installWorkspaceTrashRecovery(installedContext, outcome: WorkspaceIndeterminateItemTrash(
            source: installedContext.source, expectation: installedContext.expectation,
            reason: reason, recoveryLocation: nil, reportedTrashURL: reportedTrashURL,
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
        if let actual = outcome.actualStagedExpectation {
            context.actualStagedEntryRecoveryLocation = actual == context.expectation ? nil : context.source
        }
        context = captureReportedTrashAuthorityIfPossible(context)
        do { try persistAndInstallWorkspaceMutationRecovery(.trash(context)) }
        catch {
            workspaceMutationRecoveries[context.id] = .trash(context)
            present(error, title: "Could Not Preserve Workspace Recovery")
        }
        quarantineWorkspaceMutationSessions(recoveryID: context.id, sessions: context.records.map(\.session))
    }

    func installWorkspaceTrashCleanupRecovery(_ context: WorkspaceTrashRecoveryContext) {
        var cleanup = context
        cleanup.records = []
        cleanup.remainingSessionIDs = []
        cleanup = captureReportedTrashAuthorityIfPossible(cleanup)
        do { try persistAndInstallWorkspaceMutationRecovery(.trash(cleanup)) }
        catch {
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
        installWorkspaceMutationTextRecovery(for: records, reason: .indeterminateMutation)
        let recoveryID = UUID()
        var context = WorkspaceTrashRecoveryContext(
            id: recoveryID, source: outcome.source, expectation: outcome.expectation,
            sourceParentExpectation: sourceParentExpectation, sessionCommitState: .unknown,
            reason: outcome.reason, recoveryLocation: outcome.recoveryLocation,
            reportedTrashURL: outcome.reportedTrashURL, reportedTrashBookmarkData: nil,
            reportedTrashAuthorityLocation: nil, cleanupState: outcome.stagingCleanupState,
            actualStagedExpectation: outcome.actualStagedExpectation,
            actualStagedEntryRecoveryLocation: outcome.actualStagedExpectation == nil ? nil : outcome.source,
            records: records, remainingSessionIDs: Set(records.map { ObjectIdentifier($0.session) })
        )
        context = captureReportedTrashAuthorityIfPossible(context)
        do { try persistAndInstallWorkspaceMutationRecovery(.trash(context)) }
        catch {
            workspaceMutationRecoveries[recoveryID] = .trash(context)
            present(error, title: "Could Not Preserve Workspace Recovery")
        }
        quarantineWorkspaceMutationSessions(recoveryID: recoveryID, sessions: records.map(\.session))
        do { try persistWorkspaceMutationTextRecovery(for: records.map(\.session)) }
        catch { present(error, title: "Could Not Preserve Recovery Copy") }
    }

    func reconcileWorkspaceTrash(
        _ installedContext: WorkspaceTrashRecoveryContext
    ) throws -> WorkspaceReconciliationResult {
        let resolved = try resolveWorkspaceTrashAuthorities(installedContext)
        let context = try reconcileUnexpectedTrashStagingEntryIfNeeded(resolved)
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
                if let auth = prepared[id] {
                    editorImageAssetDocumentAuthorities[id] = RetainedEditorImageAssetDocumentAuthority(auth)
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

        throw WorkspaceMutationError.indeterminateOperation(context.source.fileURL, context.reason)
    }

    func workspaceTrashSourceIsSoleExpectedLocation(_ context: WorkspaceTrashRecoveryContext) -> Bool {
        guard context.sessionCommitState == .pending,
              context.sourceParentBookmarkData != nil,
              let sourceAuthority = context.sourceParentAuthorityLocation,
              context.expectedItemBookmarkData != nil,
              !context.expectedItemAuthorityIsUnresolved,
              let expectedItemAuthority = context.expectedItemAuthorityLocation,
              workspaceMutationExactEntryAddressMatches(sourceAuthority, context.source),
              workspaceMutationExactEntryAddressMatches(expectedItemAuthority, context.source),
              context.actualStagedExpectation == nil || context.actualStagedExpectation == context.expectation,
              context.reportedTrashBookmarkData == nil || context.reportedTrashAuthorityLocation != nil
        else { return false }
        let candidates = [
            context.recoveryLocation, context.stagingCleanupLocation,
            context.actualStagedEntryRecoveryLocation, context.reportedTrashAuthorityLocation,
        ].compactMap { $0 }
        for _ in 0 ..< 2 {
            guard workspaceMutationExactExpectationState(
                      at: context.source, expecting: context.expectation, parentExpectation: context.sourceParentExpectation
                  ) == .expected,
                  workspaceMutationExactExpectationState(
                      at: sourceAuthority, expecting: context.expectation, parentExpectation: context.sourceParentAuthorityExpectation
                  ) == .expected,
                  workspaceMutationExactExpectationState(
                      at: expectedItemAuthority, expecting: context.expectation, parentExpectation: nil
                  ) == .expected,
                  candidates.allSatisfy({ candidate in
                      workspaceMutationExactEntryAddressMatches(candidate, context.source)
                          || relocationExpectationStateIsClear(workspaceMutationExactExpectationState(
                              at: candidate, expecting: context.expectation, parentExpectation: nil
                          ))
                  })
            else { return false }
        }
        return true
    }

    func provenReportedTrashLocation(_ context: WorkspaceTrashRecoveryContext) -> WorkspaceFileSystemLocation? {
        guard context.sessionCommitState == .committed,
              context.sourceParentBookmarkData != nil,
              let sourceAuthority = context.sourceParentAuthorityLocation,
              context.expectedItemBookmarkData != nil,
              !context.expectedItemAuthorityIsUnresolved,
              let expectedItemAuthority = context.expectedItemAuthorityLocation,
              context.reportedTrashBookmarkData != nil,
              let reportedLocation = context.reportedTrashAuthorityLocation,
              workspaceMutationExactEntryAddressMatches(expectedItemAuthority, reportedLocation)
        else { return nil }
        let others = [
            context.source, sourceAuthority, context.recoveryLocation,
            context.stagingCleanupLocation, context.actualStagedEntryRecoveryLocation,
        ].compactMap { $0 }
        for _ in 0 ..< 2 {
            guard workspaceMutationExactExpectationState(
                      at: reportedLocation, expecting: context.expectation, parentExpectation: nil
                  ) == .expected,
                  workspaceMutationExactExpectationState(
                      at: expectedItemAuthority, expecting: context.expectation, parentExpectation: nil
                  ) == .expected,
                  others.allSatisfy({ candidate in
                      workspaceMutationExactEntryAddressMatches(candidate, reportedLocation)
                          || relocationExpectationStateIsClear(workspaceMutationExactExpectationState(
                              at: candidate, expecting: context.expectation,
                              parentExpectation: candidate == sourceAuthority ? context.sourceParentAuthorityExpectation : nil
                          ))
                  })
            else { return nil }
        }
        return reportedLocation
    }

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

    private func reconcileUnexpectedTrashStagingEntryIfNeeded(
        _ context: WorkspaceTrashRecoveryContext
    ) throws -> WorkspaceTrashRecoveryContext {
        let stagingLocation: WorkspaceFileSystemLocation? = if case let .removalIndeterminate(loc) = context.cleanupState {
            loc
        } else {
            context.recoveryLocation
        }
        guard let actual = context.actualStagedExpectation,
              actual != context.expectation,
              let stagingLocation,
              let target = context.actualStagedEntryRecoveryLocation
        else { return context }
        let other = target == context.source ? stagingLocation : context.source
        let otherState = workspaceMutationExactExpectationState(
            at: other, expecting: actual, parentExpectation: other == context.source ? context.sourceParentExpectation : nil
        )
        let targetExpected = workspaceMutationExactExpectationState(
            at: target, expecting: actual, parentExpectation: target == context.source ? context.sourceParentExpectation : nil
        ) == .expected
        if targetExpected, relocationExpectationStateIsClear(otherState) {
            var updated = context
            updated.actualStagedExpectation = nil
            updated.actualStagedEntryRecoveryLocation = nil
            try persistWorkspaceMutationRecoveryUpdate(.trash(updated))
            return updated
        }
        throw WorkspaceMutationError.indeterminateOperation(stagingLocation.fileURL, context.reason)
    }

    private func restoreWorkspaceTrashRecoveryLocationIfPossible(_ context: WorkspaceTrashRecoveryContext) throws -> Bool {
        guard context.sessionCommitState == .pending,
              let sourceAuthority = context.sourceParentAuthorityLocation,
              context.sourceParentBookmarkData != nil, context.sourceLeafName != nil,
              workspaceMutationExactEntryAddressMatches(sourceAuthority, context.source),
              !context.expectedItemAuthorityIsUnresolved,
              let expectedItem = context.expectedItemAuthorityLocation,
              let recoveryLocation = context.recoveryLocation,
              workspaceMutationExactEntryAddressMatches(expectedItem, recoveryLocation),
              workspaceMutationExactExpectationState(at: expectedItem, expecting: context.expectation, parentExpectation: nil) == .expected,
              workspaceMutationExactExpectationState(at: context.source, expecting: context.expectation, parentExpectation: context.sourceParentExpectation) == .missing,
              workspaceMutationExactExpectationState(at: recoveryLocation, expecting: context.expectation, parentExpectation: nil) == .expected
        else { return false }
        let recoveryParent = try WorkspaceNoFollowItemInspector.inspectParent(of: recoveryLocation)
        let retained = try WorkspaceAnchoredItemTrasher.retainedStagedEntryLocation(for: recoveryLocation)
        let outcome = WorkspaceAnchoredItemMutator.restoreIndeterminateRelocation(
            from: retained, to: context.source, expecting: context.expectation,
            sourceParentExpectation: recoveryParent, destinationParentExpectation: context.sourceParentExpectation
        )
        return try reconcileWorkspaceTrashRecoveryRelocationOutcome(outcome, context: context, recoveryLocation: recoveryLocation)
    }

    func reconcileWorkspaceTrashRecoveryRelocationOutcome(
        _ outcome: WorkspaceItemMutationOutcome<Void>,
        context: WorkspaceTrashRecoveryContext,
        recoveryLocation: WorkspaceFileSystemLocation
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
}
