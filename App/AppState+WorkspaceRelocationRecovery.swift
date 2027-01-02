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
        let srcAuth = try? captureWorkspaceMutationParentAuthority(for: plan.source, expecting: sourceParentExpectation)
        let dstAuth = try? captureWorkspaceMutationParentAuthority(
            for: plan.destination, expecting: destinationParentExpectation
        )
        let itemAuth = (try? captureWorkspaceMutationItemBookmarkAuthority(
            at: plan.source.fileURL, expecting: plan.expectation
        )) ?? (try? captureWorkspaceMutationItemBookmarkAuthority(
            at: plan.destination.fileURL, expecting: plan.expectation
        ))
        installWorkspaceMutationTextRecovery(for: plan.records, reason: .indeterminateMutation)
        let context = makeRelocationRecoveryContext(
            plan: plan, sourceParent: (sourceParentExpectation, srcAuth),
            destinationParent: (destinationParentExpectation, dstAuth), relocatedItem: itemAuth
        )
        installWorkspaceRelocationRecovery(context, reason: reason, actualMovedExpectation: actualMovedExpectation)
        do { try persistWorkspaceMutationTextRecovery(for: plan.records.map(\.session)) } catch { present(
            error,
            title: "Could Not Preserve Recovery Copy"
        ) }
    }

    func prepareWorkspaceRelocationRecoveryIntent(
        plan: WorkspaceRelocationPlan,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceRelocationRecoveryContext {
        let srcAuth = try captureWorkspaceMutationParentAuthority(for: plan.source, expecting: sourceParentExpectation)
        let itemAuth = try captureWorkspaceMutationItemBookmarkAuthority(
            at: plan.source.fileURL, expecting: plan.expectation
        )
        let dstAuth = try captureWorkspaceMutationParentAuthority(
            for: plan.destination, expecting: destinationParentExpectation
        )
        installWorkspaceMutationTextRecovery(for: plan.records, reason: .indeterminateMutation)
        let context = makeRelocationRecoveryContext(
            plan: plan, sourceParent: (sourceParentExpectation, srcAuth),
            destinationParent: (destinationParentExpectation, dstAuth), relocatedItem: itemAuth
        )
        try persistRelocationRecoveryIntent(context)
        return context
    }

    func installWorkspaceRelocationRecovery(
        _ installedContext: WorkspaceRelocationRecoveryContext,
        reason: WorkspaceItemMutationFailure, actualMovedExpectation: WorkspaceItemMutationExpectation?
    ) {
        var context = installedContext
        context.reason = reason
        context.actualMovedExpectation = actualMovedExpectation
        persistOrRetainRelocation(context, failureTitle: "Could Not Preserve Workspace Recovery")
    }

    func installWorkspaceRelocationCleanupRecovery(_ context: WorkspaceRelocationRecoveryContext) {
        persistOrRetainRelocation(context, failureTitle: "Workspace Recovery Cleanup Needs Attention")
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func resolveRelocationAuthorities(
        _ context: WorkspaceRelocationRecoveryContext
    ) throws -> ResolvedRelocationAuthorities {
        guard let record = registry.workspaceMutationOperationRecoveryRecords[context.id],
              case .relocation = record.payload
        else { return ResolvedRelocationAuthorities(context: context) }
        let restored = restoreRecordBookmarkLocators(record)
        let auth = restored.authorities
        guard case let .relocation(durable) = restored.record.payload else {
            return ResolvedRelocationAuthorities(context: context)
        }
        var updated = context
        updated.sourceParentAuthorityLocation = auth.sourceParentLocation ?? revalidatedLocation(
            context.sourceParentAuthorityLocation, parentExpectation: context.sourceParentAuthorityExpectation
        )
        updated.destinationParentAuthorityLocation = auth.destinationParentLocation ?? revalidatedLocation(
            context.destinationParentAuthorityLocation, parentExpectation: context.destinationParentAuthorityExpectation
        )
        updated.relocatedItemAuthorityLocation = auth.relocatedItemLocation
            ?? context.relocatedItemAuthorityLocation.flatMap {
                workspaceMutationExactExpectationState(at: $0, expecting: context.expectation, parentExpectation: nil)
                    == .expected ? $0 : nil
            }
        updated.sourceParentBookmarkData = durable.sourceParentBookmarkData ?? updated.sourceParentBookmarkData
        updated.sourceParentDisplayURL = durable.sourceParentDisplayURL ?? updated.sourceParentDisplayURL
        updated.destinationParentBookmarkData = durable.destinationParentBookmarkData
            ?? updated.destinationParentBookmarkData
        updated.destinationParentDisplayURL = durable.destinationParentDisplayURL ?? updated.destinationParentDisplayURL
        updated.relocatedItemBookmarkData = durable.relocatedItemBookmarkData ?? updated.relocatedItemBookmarkData
        updated.relocatedItemDisplayURL = durable.relocatedItemDisplayURL ?? updated.relocatedItemDisplayURL
        if restored.didUpdate {
            try persistWorkspaceMutationRecoveryUpdate(.relocation(updated))
        } else {
            registry.workspaceMutationRecoveries[updated.id] = .relocation(updated)
        }
        return ResolvedRelocationAuthorities(
            context: updated,
            sourceParentResolvedFromBookmark: auth.sourceParentLocation != nil,
            destinationParentResolvedFromBookmark: auth.destinationParentLocation != nil
        )
    }

    func reconcileWorkspaceRelocation(
        _ installedContext: WorkspaceRelocationRecoveryContext
    ) throws -> WorkspaceReconciliationResult {
        let context = try reconcileUnexpectedRelocationEntryIfNeeded(
            restoreEscapedRelocationEntryIfNeeded(installedContext)
        )
        let records = context.records.filter { context.remainingSessionIDs.contains(ObjectIdentifier($0.session)) }
        guard context.sessionCommitState != .unknown, workspaceRelocationPhaseTargetIsProven(context) else {
            throw WorkspaceMutationError.indeterminateOperation(context.destination.fileURL, context.reason)
        }
        let isCommitted = context.sessionCommitState == .committed
        let targetURL = isCommitted ? context.destination.fileURL : context.source.fileURL
        var prepared: [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority] = [:]
        for record in records {
            let expectedURL = isCommitted ? record.newURL : record.oldURL
            guard let binding = anchoredSessionFileBinding(for: record.session),
                  binding.identity == record.identity,
                  exactFileURLSpellingMatches(binding.location.fileURL, expectedURL)
            else { throw WorkspaceMutationError.unprovenSessionAuthority(expectedURL) }
            prepared[ObjectIdentifier(record.session)] = try prepareEditorImageAssetDocumentAuthority(
                at: isCommitted ? record.newLocation : binding.location, expecting: record.identity
            )
        }
        guard workspaceRelocationPhaseTargetIsProven(context) else {
            throw WorkspaceMutationError.indeterminateOperation(targetURL, context.reason)
        }
        for record in records {
            let id = ObjectIdentifier(record.session)
            if let auth = prepared[id] { registry.table[session: id].imageAssetAuthority = .init(auth) }
        }
        try releaseWorkspaceMutationRecovery(id: context.id)
        clearResolvedWorkspaceMutationTextRecovery(for: records.map(\.session))
        return .relocation(records)
    }

    func workspaceRelocationPhaseTargetIsProven(_ context: WorkspaceRelocationRecoveryContext) -> Bool {
        guard context.actualMovedExpectation == nil || context.actualMovedExpectation == context.expectation else {
            return false
        }
        let empty = ResolvedRelocationAuthorities(context: context)
        for _ in 0 ..< 2 {
            guard let target = workspaceRelocationTargetEntry(context),
                  workspaceMutationExactExpectationState(
                      at: target.location, expecting: context.expectation, parentExpectation: target.parentExpectation
                  ) == .expected
            else { return false }
            let authorities = relocationEntryAuthorities(empty)
            let opposite = context.sessionCommitState == .pending ? context.destination : context.source
            let oppositeState = workspaceMutationExactExpectationState(
                at: opposite, expecting: context.expectation, parentExpectation: nil
            )
            let matchesTarget: (RelocationEntryAuthority) -> Bool = { self.relocationAuthority($0, matches: target) }
            // Both durable parent-entry slots must remain inspectable before recovery is
            // released. A failed bookmark resolution may hide an escaped hard-link alias; it
            // is not evidence that the recorded slot is clear. A revalidated current-launch
            // retained location is sufficient for this proof, but an absent slot is not.
            guard authorities.count == 2,
                  authorities.contains(where: {
                      guard let loc = $0.location else { return false }
                      return matchesTarget($0) && workspaceMutationExactExpectationState(
                          at: loc, expecting: context.expectation, parentExpectation: $0.parentExpectation
                      ) == .expected
                  }),
                  authorities.allSatisfy({
                      guard let loc = $0.location else { return false }
                      return matchesTarget($0) ||
                          relocationExpectationStateIsClear(workspaceMutationExactExpectationState(
                              at: loc,
                              expecting: context.expectation,
                              parentExpectation: $0.parentExpectation
                          ))
                  }),
                  relocationExpectationStateIsClear(oppositeState),
                  relocatedItemAuthorityMatchesPhaseTarget(context, target: target)
            else { return false }
        }
        return true
    }

    private func persistOrRetainRelocation(_ context: WorkspaceRelocationRecoveryContext, failureTitle: String) {
        do { try persistAndInstallWorkspaceMutationRecovery(.relocation(context)) } catch {
            registry.workspaceMutationRecoveries[context.id] = .relocation(context)
            present(error, title: failureTitle)
        }
        quarantineWorkspaceMutationSessions(recoveryID: context.id, sessions: context.records.map(\.session))
    }

    private func makeRelocationRecoveryContext(
        plan: WorkspaceRelocationPlan,
        sourceParent: (expectation: WorkspaceItemMutationExpectation, authority: WorkspaceMutationBookmarkAuthority?),
        destinationParent: (
            expectation: WorkspaceItemMutationExpectation,
            authority: WorkspaceMutationBookmarkAuthority?
        ),
        relocatedItem: WorkspaceMutationBookmarkAuthority?
    ) -> WorkspaceRelocationRecoveryContext {
        WorkspaceRelocationRecoveryContext(
            id: UUID(), source: plan.source, destination: plan.destination, expectation: plan.expectation,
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
            sessionCommitState: (sourceParent.authority != nil && destinationParent.authority != nil)
                ? .pending : .unknown,
            reason: .namespaceChanged, actualMovedExpectation: nil,
            records: plan.records, remainingSessionIDs: Set(plan.records.map { ObjectIdentifier($0.session) })
        )
    }

    private func persistRelocationRecoveryIntent(_ context: WorkspaceRelocationRecoveryContext) throws {
        let sessions = context.records.map(\.session)
        var opError: Error?
        do { try persistWorkspaceMutationRecoveryIntent(.relocation(context)) } catch { opError = error }
        var textError: Error?
        var seen: Set<ObjectIdentifier> = []
        for session in sessions where seen.insert(ObjectIdentifier(session)).inserted {
            do { try persistWorkspaceMutationTextRecovery(for: session) } catch { textError = textError ?? error }
        }
        if let opError {
            registry.workspaceMutationRecoveries[context.id] = .relocation(context)
            if textError == nil {
                quarantineWorkspaceMutationSessions(recoveryID: context.id, sessions: sessions)
            } else if let textError {
                refreshWorkspaceMutationReconciliationPrompt()
                present(textError, title: "Could Not Preserve Recovery Copy")
            }
            throw opError
        }
        if let textError { present(textError, title: "Could Not Preserve Recovery Copy") }
    }

    private func reconcileUnexpectedRelocationEntryIfNeeded(
        _ context: WorkspaceRelocationRecoveryContext
    ) throws -> WorkspaceRelocationRecoveryContext {
        guard context.sessionCommitState == .pending,
              let actual = context.actualMovedExpectation, actual != context.expectation
        else { return context }
        let resolved = try resolveRelocationAuthorities(context).context
        let dstClear = relocationExpectationStateIsClear(workspaceMutationExactExpectationState(
            at: resolved.destination, expecting: actual, parentExpectation: resolved.destinationParentExpectation
        ))
        let srcExpected = workspaceMutationExactExpectationState(
            at: resolved.source, expecting: actual, parentExpectation: resolved.sourceParentExpectation
        ) == .expected
        guard srcExpected, dstClear else {
            throw WorkspaceMutationError.indeterminateOperation(resolved.destination.fileURL, resolved.reason)
        }
        var updated = resolved
        updated.actualMovedExpectation = nil
        try persistWorkspaceMutationRecoveryUpdate(.relocation(updated))
        return updated
    }

    private func restoreEscapedRelocationEntryIfNeeded(
        _ installedContext: WorkspaceRelocationRecoveryContext
    ) throws -> WorkspaceRelocationRecoveryContext {
        guard installedContext.sessionCommitState != .unknown,
              installedContext.actualMovedExpectation == nil
              || installedContext.actualMovedExpectation == installedContext.expectation
        else { return installedContext }
        let resolved = try resolveRelocationAuthorities(installedContext)
        var context = resolved.context
        if workspaceRelocationPhaseTargetIsProven(context) {
            if context.actualMovedExpectation != nil {
                context.actualMovedExpectation = nil
                try persistWorkspaceMutationRecoveryUpdate(.relocation(context))
            }
            return context
        }
        guard let target = workspaceRelocationTargetEntry(context),
              workspaceMutationExactExpectationState(
                  at: target.location, expecting: context.expectation, parentExpectation: target.parentExpectation
              ) == .missing
        else { return context }
        let matching = relocationEntryAuthorities(
            resolved, expecting: context.expectation, requiringBookmarkResolution: true
        )
        guard matching.count == 1, let current = matching.first, let currentLoc = current.location,
              let destination = relocationEntryAuthorities(resolved).first(where: {
                  $0.resolvedFromBookmark && relocationAuthority($0, matches: target)
              }), destination.slot != current.slot
        else { return context }
        switch WorkspaceAnchoredItemMutator.restoreIndeterminateRelocation(
            from: currentLoc, to: target.location, expecting: context.expectation,
            sourceParentExpectation: current.parentExpectation,
            destinationParentExpectation: destination.parentExpectation
        ) {
        case .movedAndDurable:
            // Re-resolve the durable item authority after the recovery rename. Reusing the
            // pre-move runtime location would make this Check Again pass prove the old escaped
            // slot even though the retained bookmark now follows the inode back to `target`.
            context = try resolveRelocationAuthorities(resolved.context).context
            if context.actualMovedExpectation != nil {
                context.actualMovedExpectation = nil
                try persistWorkspaceMutationRecoveryUpdate(.relocation(context))
            }
            return context
        case let .notMoved(failure):
            context = resolved.context
            context.reason = failure
            try persistWorkspaceMutationRecoveryUpdate(.relocation(context))
        case let .movedButIndeterminate(indeterminate):
            context = resolved.context
            context.reason = indeterminate.reason
            context.actualMovedExpectation = indeterminate.actualMovedExpectation
            try persistWorkspaceMutationRecoveryUpdate(.relocation(context))
        }
        throw WorkspaceMutationError.indeterminateOperation(target.location.fileURL, context.reason)
    }

    private func revalidatedLocation(
        _ location: WorkspaceFileSystemLocation?, parentExpectation: WorkspaceItemMutationExpectation
    ) -> WorkspaceFileSystemLocation? {
        location.flatMap { (try? WorkspaceNoFollowItemInspector.inspectParent(of: $0)) == parentExpectation ? $0 : nil }
    }

    private func relocationEntryAuthorities(
        _ resolved: ResolvedRelocationAuthorities,
        expecting expectation: WorkspaceItemMutationExpectation? = nil, requiringBookmarkResolution: Bool = false
    ) -> [RelocationEntryAuthority] {
        let ctx = resolved.context
        let entries = [
            RelocationEntryAuthority(
                slot: .source, location: ctx.sourceParentAuthorityLocation,
                parentExpectation: ctx.sourceParentAuthorityExpectation,
                resolvedFromBookmark: resolved.sourceParentResolvedFromBookmark
            ),
            RelocationEntryAuthority(
                slot: .destination, location: ctx.destinationParentAuthorityLocation,
                parentExpectation: ctx.destinationParentAuthorityExpectation,
                resolvedFromBookmark: resolved.destinationParentResolvedFromBookmark
            ),
        ]
        return entries.compactMap { entry in
            guard let loc = entry.location, !requiringBookmarkResolution || entry.resolvedFromBookmark else {
                return nil
            }
            if let expectation, workspaceMutationExactExpectationState(
                at: loc, expecting: expectation, parentExpectation: entry.parentExpectation
            ) != .expected {
                return nil
            }
            return entry
        }
    }

    private func relocatedItemAuthorityMatchesPhaseTarget(
        _ context: WorkspaceRelocationRecoveryContext, target: RelocationTargetEntry
    ) -> Bool {
        guard context.relocatedItemBookmarkData != nil || context.relocatedItemAuthorityLocation != nil else {
            return true
        }
        guard let loc = context.relocatedItemAuthorityLocation else { return false }
        let exp = loc.rootAuthority.directoryMutationExpectation
        let auth = RelocationEntryAuthority(
            slot: .relocatedItem, location: loc, parentExpectation: exp, resolvedFromBookmark: false
        )
        return relocationAuthority(auth, matches: target)
            && workspaceMutationExactExpectationState(at: loc, expecting: context.expectation, parentExpectation: exp)
            == .expected
    }

    private func workspaceRelocationTargetEntry(
        _ context: WorkspaceRelocationRecoveryContext
    ) -> RelocationTargetEntry? {
        let (location, parentExp): (WorkspaceFileSystemLocation, WorkspaceItemMutationExpectation)
        switch context.sessionCommitState {
        case .unknown: return nil
        case .pending: (location, parentExp) = (context.source, context.sourceParentExpectation)
        case .committed: (location, parentExp) = (context.destination, context.destinationParentExpectation)
        }
        guard let leaf = exactRelativePathComponents(location.relativePath).last,
              (try? WorkspaceNoFollowItemInspector.inspectParent(of: location)) == parentExp
        else { return nil }
        return RelocationTargetEntry(location: location, parentExpectation: parentExp, leafName: leaf)
    }

    private func relocationAuthority(_ authority: RelocationEntryAuthority,
                                     matches target: RelocationTargetEntry) -> Bool
    {
        guard let loc = authority.location else { return false }
        return authority.parentExpectation == target.parentExpectation
            && loc.relativePath.utf8.elementsEqual(target.leafName.utf8)
    }
}
