import Foundation
import WorkspaceKit

@MainActor
extension AppState {
    struct ResolvedRelocationAuthorities {
        var context: WorkspaceRelocationRecoveryContext
        let sourceParentResolvedFromBookmark, destinationParentResolvedFromBookmark: Bool
    }
    enum RelocationAuthoritySlot: Equatable { case source, destination, relocatedItem }
    struct RelocationEntryAuthority {
        let slot: RelocationAuthoritySlot; let location: WorkspaceFileSystemLocation
        let parentExpectation: WorkspaceItemMutationExpectation; let resolvedFromBookmark: Bool
    }
    struct RelocationTargetEntry {
        let location: WorkspaceFileSystemLocation
        let parentExpectation: WorkspaceItemMutationExpectation; let leafName: String
    }

    func installWorkspaceRelocationRecovery(
        plan: WorkspaceRelocationPlan,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation,
        reason: WorkspaceItemMutationFailure,
        actualMovedExpectation: WorkspaceItemMutationExpectation? = nil
    ) {
        let srcAuth = try? captureWorkspaceMutationParentAuthority(for: plan.source, expecting: sourceParentExpectation)
        let dstAuth = try? captureWorkspaceMutationParentAuthority(for: plan.destination, expecting: destinationParentExpectation)
        let itemAuth = (try? captureWorkspaceMutationItemBookmarkAuthority(at: plan.source.fileURL, expecting: plan.expectation))
            ?? (try? captureWorkspaceMutationItemBookmarkAuthority(at: plan.destination.fileURL, expecting: plan.expectation))
        installWorkspaceMutationTextRecovery(for: plan.records, reason: .indeterminateMutation)
        let context = makeRelocationRecoveryContext(
            plan: plan, sourceParent: (sourceParentExpectation, srcAuth),
            destinationParent: (destinationParentExpectation, dstAuth), relocatedItem: itemAuth
        )
        installWorkspaceRelocationRecovery(context, reason: reason, actualMovedExpectation: actualMovedExpectation)
        do { try persistWorkspaceMutationTextRecovery(for: plan.records.map(\.session)) }
        catch { present(error, title: "Could Not Preserve Recovery Copy") }
    }

    func prepareWorkspaceRelocationRecoveryIntent(
        plan: WorkspaceRelocationPlan,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceRelocationRecoveryContext {
        let srcAuth = try captureWorkspaceMutationParentAuthority(for: plan.source, expecting: sourceParentExpectation)
        let itemAuth = try captureWorkspaceMutationItemBookmarkAuthority(at: plan.source.fileURL, expecting: plan.expectation)
        let dstAuth = try captureWorkspaceMutationParentAuthority(for: plan.destination, expecting: destinationParentExpectation)
        installWorkspaceMutationTextRecovery(for: plan.records, reason: .indeterminateMutation)
        let context = makeRelocationRecoveryContext(
            plan: plan,
            sourceParent: (sourceParentExpectation, srcAuth),
            destinationParent: (destinationParentExpectation, dstAuth),
            relocatedItem: itemAuth
        )
        try persistRelocationRecoveryIntent(context)
        return context
    }

    func installWorkspaceRelocationRecovery(
        _ installedContext: WorkspaceRelocationRecoveryContext,
        reason: WorkspaceItemMutationFailure,
        actualMovedExpectation: WorkspaceItemMutationExpectation?
    ) {
        var context = installedContext
        context.reason = reason
        context.actualMovedExpectation = actualMovedExpectation
        do { try persistAndInstallWorkspaceMutationRecovery(.relocation(context)) }
        catch {
            workspaceMutationRecoveries[context.id] = .relocation(context)
            present(error, title: "Could Not Preserve Workspace Recovery")
        }
        quarantineWorkspaceMutationSessions(recoveryID: context.id, sessions: context.records.map(\.session))
    }

    func installWorkspaceRelocationCleanupRecovery(_ context: WorkspaceRelocationRecoveryContext) {
        do { try persistAndInstallWorkspaceMutationRecovery(.relocation(context)) }
        catch {
            workspaceMutationRecoveries[context.id] = .relocation(context)
            present(error, title: "Workspace Recovery Cleanup Needs Attention")
        }
        quarantineWorkspaceMutationSessions(recoveryID: context.id, sessions: context.records.map(\.session))
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func resolveRelocationAuthorities(_ context: WorkspaceRelocationRecoveryContext) throws -> ResolvedRelocationAuthorities {
        guard let record = workspaceMutationOperationRecoveryRecords[context.id], case .relocation = record.payload else {
            return ResolvedRelocationAuthorities(
                context: context, sourceParentResolvedFromBookmark: false, destinationParentResolvedFromBookmark: false
            )
        }
        let restored = restoreRecordBookmarkLocators(record)
        let auth = restored.authorities
        guard case let .relocation(durable) = restored.record.payload else {
            return ResolvedRelocationAuthorities(context: context, sourceParentResolvedFromBookmark: false, destinationParentResolvedFromBookmark: false)
        }
        var updated = context
        updated.sourceParentAuthorityLocation = auth.sourceParentLocation
            ?? revalidatedParentLocation(context.sourceParentAuthorityLocation, expecting: context.sourceParentAuthorityExpectation)
        updated.destinationParentAuthorityLocation = auth.destinationParentLocation
            ?? revalidatedParentLocation(context.destinationParentAuthorityLocation, expecting: context.destinationParentAuthorityExpectation)
        updated.relocatedItemAuthorityLocation = auth.relocatedItemLocation
            ?? revalidatedItemLocation(context.relocatedItemAuthorityLocation, expecting: context.expectation)
        updated.sourceParentBookmarkData = durable.sourceParentBookmarkData ?? updated.sourceParentBookmarkData
        updated.sourceParentDisplayURL = durable.sourceParentDisplayURL ?? updated.sourceParentDisplayURL
        updated.destinationParentBookmarkData = durable.destinationParentBookmarkData ?? updated.destinationParentBookmarkData
        updated.destinationParentDisplayURL = durable.destinationParentDisplayURL ?? updated.destinationParentDisplayURL
        updated.relocatedItemBookmarkData = durable.relocatedItemBookmarkData ?? updated.relocatedItemBookmarkData
        updated.relocatedItemDisplayURL = durable.relocatedItemDisplayURL ?? updated.relocatedItemDisplayURL
        if restored.didUpdate {
            try persistWorkspaceMutationRecoveryUpdate(.relocation(updated))
        } else {
            workspaceMutationRecoveries[updated.id] = .relocation(updated)
        }
        return ResolvedRelocationAuthorities(
            context: updated,
            sourceParentResolvedFromBookmark: auth.sourceParentLocation != nil,
            destinationParentResolvedFromBookmark: auth.destinationParentLocation != nil
        )
    }

    func reconcileWorkspaceRelocation(_ installedContext: WorkspaceRelocationRecoveryContext) throws -> WorkspaceReconciliationResult {
        let recovered = try restoreEscapedRelocationEntryIfNeeded(installedContext)
        let context = try reconcileUnexpectedRelocationEntryIfNeeded(recovered)
        let records = context.records.filter { context.remainingSessionIDs.contains(ObjectIdentifier($0.session)) }

        let targetURL: URL
        let prepared: [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority]
        switch context.sessionCommitState {
        case .pending where workspaceRelocationPhaseTargetIsProven(context):
            targetURL = context.source.fileURL
            prepared = try prepareRelocationImageAuthorities(records, committed: false)
        case .committed where workspaceRelocationPhaseTargetIsProven(context):
            targetURL = context.destination.fileURL
            prepared = try prepareRelocationImageAuthorities(records, committed: true)
        default:
            throw WorkspaceMutationError.indeterminateOperation(context.destination.fileURL, context.reason)
        }
        guard workspaceRelocationPhaseTargetIsProven(context) else {
            throw WorkspaceMutationError.indeterminateOperation(targetURL, context.reason)
        }
        for record in records {
            let id = ObjectIdentifier(record.session)
            if let auth = prepared[id] {
                editorImageAssetDocumentAuthorities[id] = RetainedEditorImageAssetDocumentAuthority(auth)
            }
        }
        try releaseWorkspaceMutationRecovery(id: context.id)
        clearResolvedWorkspaceMutationTextRecovery(for: records.map(\.session))
        return .relocation(records)
    }

    func workspaceRelocationPhaseTargetIsProven(_ context: WorkspaceRelocationRecoveryContext) -> Bool {
        guard context.actualMovedExpectation == nil || context.actualMovedExpectation == context.expectation else {
            return false
        }
        let empty = ResolvedRelocationAuthorities(
            context: context, sourceParentResolvedFromBookmark: false, destinationParentResolvedFromBookmark: false
        )
        for _ in 0 ..< 2 {
            guard let target = workspaceRelocationTargetEntry(context),
                  workspaceMutationExactExpectationState(
                      at: target.location, expecting: context.expectation, parentExpectation: target.parentExpectation
                  ) == .expected
            else { return false }
            let authorities = relocationEntryAuthorities(empty)
            let opposite = context.sessionCommitState == .pending ? context.destination : context.source
            let oppositeState = workspaceMutationExactExpectationState(at: opposite, expecting: context.expectation, parentExpectation: nil)
            let matchesTarget: (RelocationEntryAuthority) -> Bool = { self.relocationAuthority($0, matches: target) }
            guard authorities.count == 2,
                  authorities.contains(where: {
                      matchesTarget($0) && workspaceMutationExactExpectationState(
                          at: $0.location, expecting: context.expectation, parentExpectation: $0.parentExpectation
                      ) == .expected
                  }),
                  authorities.allSatisfy({
                      matchesTarget($0) || relocationExpectationStateIsClear(workspaceMutationExactExpectationState(
                          at: $0.location, expecting: context.expectation, parentExpectation: $0.parentExpectation
                      ))
                  }),
                  relocationExpectationStateIsClear(oppositeState),
                  relocatedItemAuthorityMatchesPhaseTarget(context, target: target)
            else { return false }
        }
        return true
    }

    private func makeRelocationRecoveryContext(
        plan: WorkspaceRelocationPlan,
        sourceParent: (expectation: WorkspaceItemMutationExpectation, authority: WorkspaceMutationBookmarkAuthority?),
        destinationParent: (expectation: WorkspaceItemMutationExpectation, authority: WorkspaceMutationBookmarkAuthority?),
        relocatedItem: WorkspaceMutationBookmarkAuthority?
    ) -> WorkspaceRelocationRecoveryContext {
        WorkspaceRelocationRecoveryContext(
            id: UUID(), source: plan.source, destination: plan.destination, expectation: plan.expectation,
            sourceParentExpectation: sourceParent.expectation, destinationParentExpectation: destinationParent.expectation,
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
            sessionCommitState: (sourceParent.authority != nil && destinationParent.authority != nil) ? .pending : .unknown,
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
            do { try persistWorkspaceMutationTextRecovery(for: session) }
            catch { textError = textError ?? error }
        }
        if let opError {
            workspaceMutationRecoveries[context.id] = .relocation(context)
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
              let actual = context.actualMovedExpectation,
              actual != context.expectation
        else { return context }
        let resolved = try resolveRelocationAuthorities(context).context
        let dstState = workspaceMutationExactExpectationState(
            at: resolved.destination, expecting: actual, parentExpectation: resolved.destinationParentExpectation
        )
        let srcExpected = workspaceMutationExactExpectationState(
            at: resolved.source, expecting: actual, parentExpectation: resolved.sourceParentExpectation
        ) == .expected
        if srcExpected, relocationExpectationStateIsClear(dstState) {
            var updated = resolved
            updated.actualMovedExpectation = nil
            try persistWorkspaceMutationRecoveryUpdate(.relocation(updated))
            return updated
        }
        throw WorkspaceMutationError.indeterminateOperation(resolved.destination.fileURL, resolved.reason)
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

        let matching = relocationEntryAuthorities(resolved, expecting: context.expectation, requiringBookmarkResolution: true)
        guard matching.count == 1, let current = matching.first,
              let destination = relocationEntryAuthorities(resolved).first(where: {
                  $0.resolvedFromBookmark && relocationAuthority($0, matches: target)
              }), destination.slot != current.slot
        else { return context }

        switch WorkspaceAnchoredItemMutator.restoreIndeterminateRelocation(
            from: current.location, to: target.location, expecting: context.expectation,
            sourceParentExpectation: current.parentExpectation, destinationParentExpectation: destination.parentExpectation
        ) {
        case .movedAndDurable:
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

    private func prepareRelocationImageAuthorities(
        _ records: [WorkspaceSessionRelocationRecord],
        committed: Bool
    ) throws -> [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority] {
        var prepared: [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority] = [:]
        for record in records {
            let expectedURL = committed ? record.newURL : record.oldURL
            guard let binding = anchoredSessionFileBinding(for: record.session),
                  binding.identity == record.identity,
                  exactFileURLSpellingMatches(binding.location.fileURL, expectedURL)
            else { throw WorkspaceMutationError.unprovenSessionAuthority(expectedURL) }
            let location = committed ? record.newLocation : binding.location
            prepared[ObjectIdentifier(record.session)] = try prepareEditorImageAssetDocumentAuthority(
                at: location, expecting: record.identity
            )
        }
        return prepared
    }

    private func revalidatedParentLocation(
        _ location: WorkspaceFileSystemLocation?, expecting parentExpectation: WorkspaceItemMutationExpectation
    ) -> WorkspaceFileSystemLocation? {
        location.flatMap { (try? WorkspaceNoFollowItemInspector.inspectParent(of: $0)) == parentExpectation ? $0 : nil }
    }

    private func revalidatedItemLocation(
        _ location: WorkspaceFileSystemLocation?, expecting expectation: WorkspaceItemMutationExpectation
    ) -> WorkspaceFileSystemLocation? {
        location.flatMap {
            workspaceMutationExactExpectationState(at: $0, expecting: expectation, parentExpectation: nil) == .expected ? $0 : nil
        }
    }

    private func relocationEntryAuthorities(
        _ resolved: ResolvedRelocationAuthorities,
        expecting expectation: WorkspaceItemMutationExpectation? = nil,
        requiringBookmarkResolution: Bool = false
    ) -> [RelocationEntryAuthority] {
        let c = resolved.context
        let pairs: [(RelocationAuthoritySlot, WorkspaceFileSystemLocation?, WorkspaceItemMutationExpectation, Bool)] = [
            (.source, c.sourceParentAuthorityLocation, c.sourceParentAuthorityExpectation, resolved.sourceParentResolvedFromBookmark),
            (.destination, c.destinationParentAuthorityLocation, c.destinationParentAuthorityExpectation, resolved.destinationParentResolvedFromBookmark),
        ]
        return pairs.compactMap { slot, loc, exp, fromBookmark in
            guard let loc, !requiringBookmarkResolution || fromBookmark else { return nil }
            if let expectation,
               workspaceMutationExactExpectationState(at: loc, expecting: expectation, parentExpectation: exp) != .expected
            { return nil }
            return RelocationEntryAuthority(slot: slot, location: loc, parentExpectation: exp, resolvedFromBookmark: fromBookmark)
        }
    }

    private func relocatedItemAuthorityMatchesPhaseTarget(
        _ context: WorkspaceRelocationRecoveryContext, target: RelocationTargetEntry
    ) -> Bool {
        guard context.relocatedItemBookmarkData != nil || context.relocatedItemAuthorityLocation != nil else { return true }
        guard let loc = context.relocatedItemAuthorityLocation else { return false }
        let exp = loc.rootAuthority.directoryMutationExpectation
        let auth = RelocationEntryAuthority(slot: .relocatedItem, location: loc, parentExpectation: exp, resolvedFromBookmark: false)
        return relocationAuthority(auth, matches: target)
            && workspaceMutationExactExpectationState(at: loc, expecting: context.expectation, parentExpectation: exp) == .expected
    }

    private func workspaceRelocationTargetEntry(_ context: WorkspaceRelocationRecoveryContext) -> RelocationTargetEntry? {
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

    private func relocationAuthority(_ authority: RelocationEntryAuthority, matches target: RelocationTargetEntry) -> Bool {
        authority.parentExpectation == target.parentExpectation
            && authority.location.relativePath.utf8.elementsEqual(target.leafName.utf8)
    }
}
