import Foundation
import WorkspaceKit

private struct ResolvedRelocationAuthorities {
    var context: WorkspaceRelocationRecoveryContext, srcFromBookmark = false, dstFromBookmark = false
}

private enum RelocationSlot: Equatable { case source, destination, relocatedItem }
private struct RelocationEntry {
    let slot: RelocationSlot, location: FSLocation?, parentExp: ItemExp, fromBookmark: Bool
}

private struct RelocationTarget { let location: FSLocation, parentExp: ItemExp, leafName: String }

@MainActor
extension AppState {
    func installWorkspaceRelocationRecovery(
        plan: WorkspaceRelocationPlan, sourceParentExpectation: ItemExp, destinationParentExpectation: ItemExp,
        reason: WorkspaceItemMutationFailure, actualMovedExpectation: ItemExp? = nil
    ) {
        let srcAuth = try? captureWorkspaceMutationParentAuthority(for: plan.source, expecting: sourceParentExpectation)
        let dstAuth = try? captureWorkspaceMutationParentAuthority(
            for: plan.destination,
            expecting: destinationParentExpectation
        )
        let itemAuth = (try? captureWorkspaceMutationItemBookmarkAuthority(
            at: plan.source.fileURL,
            expecting: plan.expectation
        ))
            ?? (try? captureWorkspaceMutationItemBookmarkAuthority(
                at: plan.destination.fileURL,
                expecting: plan.expectation
            ))
        installWorkspaceMutationTextRecovery(
            for: plan.records.map { ($0.session, $0.oldURL) },
            reason: .indeterminateMutation
        )
        let ctx = makeRelocationContext(
            plan: plan, src: (sourceParentExpectation, srcAuth), dst: (destinationParentExpectation, dstAuth),
            item: itemAuth
        )
        installWorkspaceRelocationRecovery(ctx, reason: reason, actualMovedExpectation: actualMovedExpectation)
        presentError(title: "Could Not Preserve Recovery Copy") {
            try persistWorkspaceMutationTextRecovery(for: plan.records.map(\.session))
        }
    }

    func prepareWorkspaceRelocationRecoveryIntent(
        plan: WorkspaceRelocationPlan, sourceParentExpectation: ItemExp, destinationParentExpectation: ItemExp
    ) throws -> WorkspaceRelocationRecoveryContext {
        let srcAuth = try captureWorkspaceMutationParentAuthority(for: plan.source, expecting: sourceParentExpectation)
        let itemAuth = try captureWorkspaceMutationItemBookmarkAuthority(
            at: plan.source.fileURL,
            expecting: plan.expectation
        )
        let dstAuth = try captureWorkspaceMutationParentAuthority(
            for: plan.destination,
            expecting: destinationParentExpectation
        )
        installWorkspaceMutationTextRecovery(
            for: plan.records.map { ($0.session, $0.oldURL) },
            reason: .indeterminateMutation
        )
        let ctx = makeRelocationContext(
            plan: plan, src: (sourceParentExpectation, srcAuth), dst: (destinationParentExpectation, dstAuth),
            item: itemAuth
        )
        try persistRelocationRecoveryIntent(ctx); return ctx
    }

    func installWorkspaceRelocationRecovery(
        _ installedContext: WorkspaceRelocationRecoveryContext,
        reason: WorkspaceItemMutationFailure, actualMovedExpectation: ItemExp?
    ) {
        var ctx = installedContext
        ctx.data.reason = reason; ctx.data.actualMovedExpectation = actualMovedExpectation?.recordExpectation
        persistOrRetainRelocation(ctx, failureTitle: "Could Not Preserve Workspace Recovery")
    }

    func installWorkspaceRelocationCleanupRecovery(_ ctx: WorkspaceRelocationRecoveryContext) {
        persistOrRetainRelocation(ctx, failureTitle: "Workspace Recovery Cleanup Needs Attention")
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func resolveRelocationContext(_ ctx: WorkspaceRelocationRecoveryContext) throws
        -> WorkspaceRelocationRecoveryContext
    {
        try resolveRelocationAuthorities(ctx).context
    }

    private func resolveRelocationAuthorities(_ ctx: WorkspaceRelocationRecoveryContext) throws
        -> ResolvedRelocationAuthorities
    {
        guard let restored = try restorePersistedOperationRecord(id: ctx.id, persistIfUpdated: false),
              case let .relocation(durable) = restored.record.payload
        else { return ResolvedRelocationAuthorities(context: ctx) }
        let auth = restored.authorities; var updated = ctx
        updated.locations[.relocSrcParent] = auth[.relocSrcParent]
            ?? revalidatedLocation(
                ctx.locations[.relocSrcParent],
                parentExp: ctx.data.sourceLocatorParentExpectation.runtimeValue
            )
        updated.locations[.relocDstParent] = auth[.relocDstParent]
            ?? revalidatedLocation(
                ctx.locations[.relocDstParent],
                parentExp: ctx.data.destinationLocatorParentExpectation.runtimeValue
            )
        updated.locations[.relocItem] = auth[.relocItem] ?? ctx.locations[.relocItem].flatMap {
            mutationExpectationState(at: $0, expecting: ctx.data.expectation.runtimeValue) == .expected ? $0 : nil
        }
        updated.data.mergeDurableLocators(from: durable)
        if restored.didUpdate {
            try persistWorkspaceMutationRecoveryUpdate(.relocation(updated))
        } else { registry.mutationRecoveries[updated.id] = .relocation(updated) }
        return .init(
            context: updated,
            srcFromBookmark: auth[.relocSrcParent] != nil,
            dstFromBookmark: auth[.relocDstParent] != nil
        )
    }

    func reconcileWorkspaceRelocation(_ installedContext: WorkspaceRelocationRecoveryContext) throws
        -> WorkspaceReconciliationResult
    {
        let ctx = try reconcileUnexpectedRelocation(restoreEscapedRelocation(installedContext))
        let records = ctx.records.filter { ctx.remainingSessionIDs.contains(ObjectIdentifier($0.session)) }
        guard ctx.sessionCommitState != .unknown, isRelocationPhaseProven(ctx) else {
            throw MutErr.indeterminateOperation(ctx.destination.fileURL, ctx.data.reason)
        }
        let isCommitted = ctx.sessionCommitState == .committed
        let targetURL = isCommitted ? ctx.destination.fileURL : ctx.source.fileURL
        let targets: [RecoveryAuthorityTarget] = try records.map { rec in
            let expectedURL = isCommitted ? rec.newURL : rec.oldURL
            guard let binding = anchoredSessionFileBinding(for: rec.session),
                  binding.identity == rec.identity, binding.location.fileURL.matchesPath(expectedURL)
            else { throw MutErr.unprovenSessionAuthority(expectedURL) }
            return .init(
                session: rec.session,
                location: isCommitted ? rec.newLocation : binding.location,
                identity: rec.identity
            )
        }
        let prepared = try prepareRecoveredSessionImageAuthorities(for: targets)
        guard isRelocationPhaseProven(ctx) else { throw MutErr.indeterminateOperation(targetURL, ctx.data.reason) }
        try finalizeRecoveredSessionAuthorities(prepared, recoveryID: ctx.id, sessions: records.map(\.session))
        return .relocation(records)
    }

    func isRelocationPhaseProven(_ ctx: WorkspaceRelocationRecoveryContext) -> Bool {
        let exp = ctx.data.expectation.runtimeValue
        guard ctx.data.actualMovedExpectation == nil || ctx.data.actualMovedExpectation == ctx.data.expectation
        else { return false }
        let empty = ResolvedRelocationAuthorities(context: ctx)
        return mutationProvenTwice {
            guard let target = relocationTarget(ctx),
                  mutationExpectationState(at: target.location, expecting: exp, parent: target.parentExp) == .expected
            else { return false }
            let entries = relocationEntries(empty)
            let opposite = ctx.sessionCommitState == .pending ? ctx.destination : ctx.source
            let matchesTarget: (RelocationEntry) -> Bool = { self.relocationEntry($0, matches: target) }
            return entries.count == 2
                && entries.contains {
                    guard let loc = $0.location else { return false }
                    return matchesTarget($0) && mutationExpectationState(
                        at: loc,
                        expecting: exp,
                        parent: $0.parentExp
                    ) ==
                        .expected
                }
                && entries.allSatisfy {
                    guard let loc = $0.location else { return false }
                    return matchesTarget($0)
                        || mutationLocationClear(mutationExpectationState(
                            at: loc,
                            expecting: exp,
                            parent: $0.parentExp
                        ))
                }
                && mutationLocationClear(mutationExpectationState(at: opposite, expecting: exp))
                && itemMatchesRelocationTarget(ctx, target: target)
        }
    }

    private func persistOrRetainRelocation(_ ctx: WorkspaceRelocationRecoveryContext, failureTitle: String) {
        persistAndInstallOrRetainRecovery(.relocation(ctx), failureTitle: failureTitle)
        quarantineWorkspaceMutationSessions(recoveryID: ctx.id, sessions: ctx.records.map(\.session))
    }

    private func makeRelocationContext(
        plan: WorkspaceRelocationPlan,
        src: (ItemExp, WorkspaceMutationBookmarkAuthority?), dst: (ItemExp, WorkspaceMutationBookmarkAuthority?),
        item: WorkspaceMutationBookmarkAuthority?
    ) -> WorkspaceRelocationRecoveryContext {
        var locs: [RecoveryLocatorSlot: FSLocation] = [:]
        locs[.relocSrcParent] = src.1?.location; locs[.relocDstParent] = dst.1?.location; locs[.relocItem] = item?
            .location
        let (srcExp, dstExp) = (src.0.recordExpectation, dst.0.recordExpectation)
        return .init(
            id: UUID(), source: plan.source, destination: plan.destination,
            data: .init(
                sourceRelativePath: plan.source.relativePath, destinationRelativePath: plan.destination.relativePath,
                expectation: plan.expectation.recordExpectation,
                sourceParentExpectation: srcExp, destinationParentExpectation: dstExp,
                sourceParentBookmarkData: src.1?.bookmarkData, sourceParentDisplayURL: src.1?.displayURL,
                sourceLeafName: src.1?.location.relativePath, sourceParentAuthorityExpectation: srcExp,
                destinationParentBookmarkData: dst.1?.bookmarkData, destinationParentDisplayURL: dst.1?.displayURL,
                destinationLeafName: dst.1?.location.relativePath, destinationParentAuthorityExpectation: dstExp,
                relocatedItemBookmarkData: item?.bookmarkData, relocatedItemDisplayURL: item?.displayURL,
                sessionCommitPhase: (src.1 != nil && dst.1 != nil) ? .pendingSessionCommit : nil,
                reason: .namespaceChanged, actualMovedExpectation: nil
            ),
            locations: locs, records: plan.records,
            remainingSessionIDs: Set(plan.records.map { ObjectIdentifier($0.session) })
        )
    }

    private func persistRelocationRecoveryIntent(_ ctx: WorkspaceRelocationRecoveryContext) throws {
        let sessions = ctx.records.map(\.session); var opError: Error?; var textError: Error?
        do { try persistWorkspaceMutationRecoveryIntent(.relocation(ctx)) } catch { opError = error }
        var seen: Set<ObjectIdentifier> = []
        for session in sessions where seen.insert(ObjectIdentifier(session)).inserted {
            do { try persistWorkspaceMutationTextRecovery(for: session) } catch { textError = textError ?? error }
        }
        if let opError {
            registry.mutationRecoveries[ctx.id] = .relocation(ctx)
            if textError == nil {
                quarantineWorkspaceMutationSessions(recoveryID: ctx.id, sessions: sessions)
            } else if let textError {
                refreshWorkspaceMutationReconciliationPrompt(); present(
                    textError,
                    title: "Could Not Preserve Recovery Copy"
                )
            }
            throw opError
        }
        if let textError { present(textError, title: "Could Not Preserve Recovery Copy") }
    }

    private func reconcileUnexpectedRelocation(_ ctx: WorkspaceRelocationRecoveryContext) throws
        -> WorkspaceRelocationRecoveryContext
    {
        guard ctx.sessionCommitState == .pending,
              let actual = ctx.data.actualMovedExpectation?.runtimeValue, actual != ctx.data.expectation.runtimeValue
        else { return ctx }
        var updated = try resolveRelocationAuthorities(ctx).context
        try verifyUnexpectedMutationEntryRestored(
            expected: (updated.source, updated.data.sourceParentExpectation.runtimeValue),
            cleared: (updated.destination, updated.data.destinationParentExpectation.runtimeValue),
            actual: actual, failureURL: updated.destination.fileURL, reason: updated.data.reason
        )
        updated.data.actualMovedExpectation = nil; try persistWorkspaceMutationRecoveryUpdate(.relocation(updated))
        return updated
    }

    private func restoreEscapedRelocation(_ installedContext: WorkspaceRelocationRecoveryContext) throws
        -> WorkspaceRelocationRecoveryContext
    {
        let exp = installedContext.data.expectation.runtimeValue
        guard installedContext.sessionCommitState != .unknown,
              installedContext.data.actualMovedExpectation == nil
              || installedContext.data.actualMovedExpectation == installedContext.data.expectation
        else { return installedContext }
        let resolved = try resolveRelocationAuthorities(installedContext); var ctx = resolved.context
        if isRelocationPhaseProven(ctx) {
            if ctx.data.actualMovedExpectation != nil {
                ctx.data.actualMovedExpectation = nil; try persistWorkspaceMutationRecoveryUpdate(.relocation(ctx))
            }
            return ctx
        }
        let matching = relocationEntries(resolved, expecting: exp, requiringBookmark: true)
        guard let target = relocationTarget(ctx),
              mutationExpectationState(at: target.location, expecting: exp, parent: target.parentExp) == .missing,
              matching.count == 1, let current = matching.first, let currentLoc = current.location,
              let dest = relocationEntries(resolved).first(where: { $0.fromBookmark && relocationEntry(
                  $0,
                  matches: target
              ) }),
              dest.slot != current.slot
        else { return ctx }
        switch WorkspaceAnchoredItemMutator.restoreIndeterminateRelocation(
            from: currentLoc, to: target.location, expecting: exp,
            sourceParentExpectation: current.parentExp, destinationParentExpectation: dest.parentExp
        ) {
        case .movedAndDurable:
            ctx = try resolveRelocationAuthorities(resolved.context).context
            if ctx.data.actualMovedExpectation != nil {
                ctx.data.actualMovedExpectation = nil; try persistWorkspaceMutationRecoveryUpdate(.relocation(ctx))
            }
            return ctx
        case let .notMoved(failure):
            ctx = resolved.context; ctx.data
                .reason = failure; try persistWorkspaceMutationRecoveryUpdate(.relocation(ctx))
        case let .movedButIndeterminate(ind):
            ctx = resolved.context; ctx.data.reason = ind.reason
            ctx.data.actualMovedExpectation = ind.actualMovedExpectation?.recordExpectation
            try persistWorkspaceMutationRecoveryUpdate(.relocation(ctx))
        }
        throw MutErr.indeterminateOperation(target.location.fileURL, ctx.data.reason)
    }

    private func revalidatedLocation(_ loc: FSLocation?, parentExp: ItemExp) -> FSLocation? {
        loc.flatMap { (try? WorkspaceNoFollowItemInspector.inspectParent(of: $0)) == parentExp ? $0 : nil }
    }

    private func relocationEntries(
        _ resolved: ResolvedRelocationAuthorities, expecting exp: ItemExp? = nil, requiringBookmark: Bool = false
    ) -> [RelocationEntry] {
        let ctx = resolved.context
        let entries = [
            RelocationEntry(
                slot: .source, location: ctx.locations[.relocSrcParent],
                parentExp: ctx.data.sourceLocatorParentExpectation.runtimeValue, fromBookmark: resolved.srcFromBookmark
            ),
            RelocationEntry(
                slot: .destination, location: ctx.locations[.relocDstParent],
                parentExp: ctx.data.destinationLocatorParentExpectation.runtimeValue,
                fromBookmark: resolved.dstFromBookmark
            ),
        ]
        return entries.filter { entry in
            guard let loc = entry.location, !requiringBookmark || entry.fromBookmark else { return false }
            return exp
                .map { mutationExpectationState(at: loc, expecting: $0, parent: entry.parentExp) == .expected } ?? true
        }
    }

    private func itemMatchesRelocationTarget(_ ctx: WorkspaceRelocationRecoveryContext,
                                             target: RelocationTarget) -> Bool
    {
        guard ctx.data.relocatedItemBookmarkData != nil || ctx.locations[.relocItem] != nil else { return true }
        guard let loc = ctx.locations[.relocItem] else { return false }
        let exp = loc.rootAuthority.directoryMutationExpectation
        let auth = RelocationEntry(slot: .relocatedItem, location: loc, parentExp: exp, fromBookmark: false)
        return relocationEntry(auth, matches: target)
            && mutationExpectationState(at: loc, expecting: ctx.data.expectation.runtimeValue, parent: exp) == .expected
    }

    private func relocationTarget(_ ctx: WorkspaceRelocationRecoveryContext) -> RelocationTarget? {
        let (loc, parentExp): (FSLocation, ItemExp)
        switch ctx.sessionCommitState {
        case .unknown: return nil
        case .pending: (loc, parentExp) = (ctx.source, ctx.data.sourceParentExpectation.runtimeValue)
        case .committed: (loc, parentExp) = (ctx.destination, ctx.data.destinationParentExpectation.runtimeValue)
        }
        guard let leaf = exactRelativePathComponents(loc.relativePath).last,
              (try? WorkspaceNoFollowItemInspector.inspectParent(of: loc)) == parentExp
        else { return nil }
        return .init(location: loc, parentExp: parentExp, leafName: leaf)
    }

    private func relocationEntry(_ auth: RelocationEntry, matches target: RelocationTarget) -> Bool {
        guard let loc = auth.location else { return false }
        return auth.parentExp == target.parentExp && loc.relativePath.utf8.elementsEqual(target.leafName.utf8)
    }
}
