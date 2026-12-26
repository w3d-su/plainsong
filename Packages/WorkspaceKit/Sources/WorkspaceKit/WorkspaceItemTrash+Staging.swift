import Darwin
import Foundation
import WorkspaceCore

extension WorkspaceAnchoredItemTrasher {
    struct TrashRunContext {
        let source: WorkspaceFileSystemLocation
        let expectation: WorkspaceItemMutationExpectation
        let sourceParentExpectation: WorkspaceItemMutationExpectation
        let stagingPlan: WorkspaceItemTrashStagingPlan
    }

    struct StagedTrashContext {
        let source: WorkspaceFileSystemLocation
        let stagedLocation: WorkspaceFileSystemLocation
        let expectation: WorkspaceItemMutationExpectation
        let removeDir: () -> WorkspaceTrashStagingCleanupState
    }

    struct StagedTrashPreparation {
        let context: StagedTrashContext
        let recycleRequest: WorkspaceItemRecycleRequest
    }

    enum StageForTrashResult {
        case staged(StagedTrashPreparation)
        case finished(WorkspaceItemTrashOutcome)
    }

    private enum StagingDirCreation {
        case created(WorkspaceItemMutationExpectation)
        case notCreated(WorkspaceItemMutationFailure)
        case createdButUnproven(WorkspaceItemMutationExpectation, WorkspaceItemMutationFailure)
        case createdButUnidentified(WorkspaceTrashStagingCleanupState, WorkspaceItemMutationFailure)
    }

    private enum RetainedState { case expected, missing, mismatch }

    static func prepareAndStageForTrash(_ run: TrashRunContext) -> StageForTrashResult {
        let recycleRequest: WorkspaceItemRecycleRequest
        do {
            recycleRequest = try prepareRecycleRequest(
                source: run.source, expectation: run.expectation, stagingPlan: run.stagingPlan
            )
        } catch {
            return .finished(.notTrashed(.init(
                source: run.source, expectation: run.expectation,
                reason: failure(for: error), stagingCleanupState: .notCreated
            )))
        }

        let dirExp: WorkspaceItemMutationExpectation
        switch createStagingDirectory(for: run.stagingPlan) {
        case let .created(exp): dirExp = exp
        case let .notCreated(reason):
            return .finished(.notTrashed(.init(
                source: run.source, expectation: run.expectation, reason: reason, stagingCleanupState: .notCreated
            )))
        case let .createdButUnproven(exp, reason):
            let cleanup = removeStagingDirectory(
                run.stagingPlan.stagingDirectoryLocation, stagedLocation: run.stagingPlan.stagingLocation,
                rootParentExpectation: run.stagingPlan.rootParentExpectation, expecting: exp
            )
            return .finished(.notTrashed(.init(
                source: run.source, expectation: run.expectation, reason: reason, stagingCleanupState: cleanup
            )))
        case let .createdButUnidentified(cleanup, reason):
            return .finished(.notTrashed(.init(
                source: run.source, expectation: run.expectation, reason: reason, stagingCleanupState: cleanup
            )))
        }

        let stagedLocation = run.stagingPlan.stagingLocation
        let removeDir: () -> WorkspaceTrashStagingCleanupState = {
            removeStagingDirectory(
                run.stagingPlan.stagingDirectoryLocation, stagedLocation: stagedLocation,
                rootParentExpectation: run.stagingPlan.rootParentExpectation, expecting: dirExp
            )
        }
        let context = StagedTrashContext(
            source: run.source, stagedLocation: stagedLocation, expectation: run.expectation, removeDir: removeDir
        )
        return relocateIntoStaging(
            run: run, dirExp: dirExp, context: context, recycleRequest: recycleRequest
        )
    }

    private static func relocateIntoStaging(
        run: TrashRunContext,
        dirExp: WorkspaceItemMutationExpectation,
        context: StagedTrashContext,
        recycleRequest: WorkspaceItemRecycleRequest
    ) -> StageForTrashResult {
        switch WorkspaceAnchoredItemMutator.relocate(
            run.source, to: context.stagedLocation, expecting: run.expectation,
            sourceParentExpectation: run.sourceParentExpectation, destinationParentExpectation: dirExp,
            preparingCommit: { rel in
                guard try WorkspaceNoFollowItemInspector.inspect(at: rel.destination) == run.expectation else {
                    throw WorkspaceItemMutationFailure.sourceChanged
                }
            }
        ) {
        case let .notMoved(reason):
            return .finished(.notTrashed(.init(
                source: run.source, expectation: run.expectation,
                reason: reason, stagingCleanupState: context.removeDir()
            )))
        case let .movedButIndeterminate(indet):
            if retainedState(at: run.source, expecting: run.expectation) == .expected,
               (try? WorkspaceNoFollowItemInspector.inspectParent(of: run.source)) == run.sourceParentExpectation,
               retainedState(at: context.stagedLocation, expecting: run.expectation) == .missing
            {
                return .finished(.notTrashed(.init(
                    source: run.source, expectation: run.expectation,
                    reason: indet.reason, stagingCleanupState: context.removeDir()
                )))
            }
            return .finished(indeterminateOutcome(
                context, reason: indet.reason, reportedTrashURL: nil, actualStaged: indet.actualMovedExpectation
            ))
        case .movedAndDurable:
            return .staged(StagedTrashPreparation(context: context, recycleRequest: recycleRequest))
        }
    }

    static func recycleStagedItem(
        _ staged: StagedTrashPreparation,
        recycler: any WorkspaceItemRecycling
    ) async -> WorkspaceItemTrashOutcome {
        let context = staged.context
        let stagedRequest = staged.recycleRequest.retargeted(to: context.stagedLocation.fileURL)
        let mapping: [UUID: URL]
        do {
            mapping = try await recycler.recycle([stagedRequest])
        } catch {
            return reconcilePostStage(context, reason: .recyclerFailed, reportedTrashURL: nil)
        }
        guard let trashURL = mapping[stagedRequest.id],
              noFollowExpectation(at: trashURL) == context.expectation,
              retainedState(at: context.stagedLocation, expecting: context.expectation) == .missing,
              retainedState(at: context.source, expecting: context.expectation) == .missing
        else {
            return reconcilePostStage(context, reason: .sourceChanged, reportedTrashURL: mapping[stagedRequest.id])
        }
        return .trashed(.init(
            source: context.source,
            expectation: context.expectation,
            trashURL: trashURL,
            stagingCleanupState: context.removeDir()
        ))
    }

    static func isStagingDirectoryName(_ name: Substring) -> Bool {
        name.hasPrefix(stagingDirectoryPrefix)
            && UUID(uuidString: String(name.dropFirst(stagingDirectoryPrefix.count))) != nil
    }

    private static func prepareRecycleRequest(
        source: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation,
        stagingPlan: WorkspaceItemTrashStagingPlan
    ) throws -> WorkspaceItemRecycleRequest {
        let dir = stagingPlan.stagingDirectoryLocation
        guard dir.rootAuthority == source.rootAuthority,
              stagingPlan.stagingLocation.rootAuthority == source.rootAuthority
        else {
            throw WorkspaceItemMutationFailure.differentRootAuthority
        }
        guard stagingPlan.rootParentExpectation == dir.rootAuthority.directoryMutationExpectation,
              let leaf = source.relativePath.splitOnPathSeparator().last,
              !dir.relativePath.containsPathSeparator, isStagingDirectoryName(Substring(dir.relativePath)),
              stagingPlan.stagingLocation.relativePath.utf8.elementsEqual("\(dir.relativePath)/\(leaf)".utf8),
              try WorkspaceNoFollowItemInspector.inspectParent(of: dir) == stagingPlan.rootParentExpectation
        else { throw WorkspaceItemMutationFailure.destinationChanged }

        guard retainedState(at: source, expecting: expectation) == .expected else {
            throw WorkspaceItemMutationFailure.sourceChanged
        }
        let request = try WorkspaceItemRecycleRequest(
            fileURL: source.fileURL, followSymlink: expectation.kind != .symbolicLink
        )
        guard try noFollowExpectation(at: request.resolvedFileURL()) == expectation,
              retainedState(at: source, expecting: expectation) == .expected
        else { throw WorkspaceItemMutationFailure.sourceChanged }
        return request
    }

    private static func createStagingDirectory(for plan: WorkspaceItemTrashStagingPlan) -> StagingDirCreation {
        let dir = plan.stagingDirectoryLocation
        do {
            return try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: dir) {
                try WorkspaceAnchoredFileSystem.withAnchoredParent(at: dir, hooks: .production) { chain, parent, leaf in
                    try WorkspaceAnchoredFileSystem.validateDirectoryMutationExpectation(
                        parentDescriptor: parent, expectation: plan.rootParentExpectation
                    )
                    try chain.validateNamespace()
                    guard leaf.withCStringPreservingErrno({ Darwin.mkdirat(parent, $0, 0o700) }) == 0 else {
                        return .notCreated(errno == EEXIST ? .destinationExists : .unreadable)
                    }
                    return verifyCreatedStagingDirectory(plan: plan, chain: chain, parent: parent, leaf: leaf)
                }
            }
        } catch WorkspaceAnchoredFileSystemError.cancelled {
            return .notCreated(.cancelled)
        } catch {
            return .notCreated(error as? WorkspaceItemMutationFailure ?? .destinationChanged)
        }
    }

    private static func verifyCreatedStagingDirectory(
        plan: WorkspaceItemTrashStagingPlan,
        chain: WorkspaceAnchoredFileSystem.DirectoryDescriptorChain,
        parent: Int32,
        leaf: String
    ) -> StagingDirCreation {
        WorkspaceAnchoredFileSystem.$ignoresInheritedTaskCancellation.withValue(true) {
            let entry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
            do {
                entry = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                    parentDescriptor: parent,
                    component: leaf
                )
            } catch WorkspaceAnchoredFileSystemError.missing {
                return .createdButUnidentified(.removed, .namespaceChanged)
            } catch {
                return .createdButUnidentified(.removalIndeterminate(plan.stagingLocation), .namespaceChanged)
            }
            guard entry.isDirectory else {
                return .createdButUnidentified(.removalIndeterminate(plan.stagingLocation), .namespaceChanged)
            }
            do {
                try WorkspaceAnchoredFileSystem.syncDirectory(parent)
            } catch {
                return .createdButUnproven(entry.mutationExpectation, .durabilityFailed)
            }
            do {
                try chain.validateNamespace()
            } catch {
                return .createdButUnproven(entry.mutationExpectation, .namespaceChanged)
            }
            return .created(entry.mutationExpectation)
        }
    }

    static func removeStagingDirectory(
        _ directory: WorkspaceFileSystemLocation,
        stagedLocation: WorkspaceFileSystemLocation,
        rootParentExpectation: WorkspaceItemMutationExpectation,
        expecting dirExp: WorkspaceItemMutationExpectation?
    ) -> WorkspaceTrashStagingCleanupState {
        WorkspaceAnchoredFileSystem.$ignoresInheritedTaskCancellation.withValue(true) {
            guard retainedState(
                at: stagedLocation,
                expecting: WorkspaceItemMutationExpectation(identity: .init(device: 0, inode: 0), kind: .other)
            ) == .missing else {
                return .removalIndeterminate(stagedLocation)
            }
            let removed = (try? WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: directory) {
                try WorkspaceAnchoredFileSystem.withAnchoredParent(
                    at: directory, hooks: .production
                ) { chain, parent, leaf in
                    try WorkspaceAnchoredFileSystem.validateDirectoryMutationExpectation(
                        parentDescriptor: parent, expectation: rootParentExpectation
                    )
                    let entry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
                    do {
                        entry = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                            parentDescriptor: parent, component: leaf
                        )
                    } catch WorkspaceAnchoredFileSystemError.missing {
                        return true
                    }
                    guard entry.isDirectory,
                          dirExp.map({ $0 == entry.mutationExpectation }) ?? true
                    else { return false }
                    try chain.validateNamespace()
                    let res = leaf.withCStringPreservingErrno { Darwin.unlinkat(parent, $0, AT_REMOVEDIR) }
                    guard res == 0 || errno == ENOENT else { return false }
                    try WorkspaceAnchoredFileSystem.syncDirectory(parent)
                    do {
                        _ = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                            parentDescriptor: parent, component: leaf
                        )
                        return false
                    } catch WorkspaceAnchoredFileSystemError.missing {
                        return true
                    }
                }
            }) ?? false
            return removed ? .removed : .removalIndeterminate(stagedLocation)
        }
    }

    private static func reconcilePostStage(
        _ context: StagedTrashContext,
        reason: WorkspaceItemMutationFailure,
        reportedTrashURL: URL?
    ) -> WorkspaceItemTrashOutcome {
        if retainedState(at: context.source, expecting: context.expectation) == .expected,
           retainedState(at: context.stagedLocation, expecting: context.expectation) == .missing
        {
            return .notTrashed(.init(
                source: context.source, expectation: context.expectation,
                reason: reason, stagingCleanupState: context.removeDir()
            ))
        }
        let actual = (try? WorkspaceNoFollowItemInspector.inspect(at: context.stagedLocation))
            .flatMap { $0 == context.expectation ? nil : $0 }
        let effectiveTrash = retainedState(at: context.stagedLocation, expecting: context.expectation) == .expected
            ? nil
            : reportedTrashURL
        return indeterminateOutcome(
            context, reason: reason, reportedTrashURL: effectiveTrash, actualStaged: actual
        )
    }

    private static func indeterminateOutcome(
        _ context: StagedTrashContext,
        reason: WorkspaceItemMutationFailure,
        reportedTrashURL: URL?,
        actualStaged: WorkspaceItemMutationExpectation?
    ) -> WorkspaceItemTrashOutcome {
        let recovery = [context.source, context.stagedLocation].first {
            retainedState(at: $0, expecting: context.expectation) == .expected
        }
        let cleanup: WorkspaceTrashStagingCleanupState = recovery == context.stagedLocation
            ? .removalIndeterminate(context.stagedLocation)
            : context.removeDir()
        return .trashStateIndeterminate(.init(
            source: context.source, expectation: context.expectation, reason: reason, recoveryLocation: recovery,
            reportedTrashURL: reportedTrashURL, stagingCleanupState: cleanup, actualStagedExpectation: actualStaged
        ))
    }

    private static func retainedState(
        at loc: WorkspaceFileSystemLocation,
        expecting exp: WorkspaceItemMutationExpectation
    ) -> RetainedState {
        do {
            return try WorkspaceNoFollowItemInspector.inspect(at: loc) == exp ? .expected : .mismatch
        } catch WorkspaceAnchoredFileSystemError.missing {
            return .missing
        } catch {
            return .mismatch
        }
    }

    private static func noFollowExpectation(at url: URL) -> WorkspaceItemMutationExpectation? {
        guard let path = try? WorkspaceLiteralFileURL.absolutePath(of: url) else { return nil }
        var status = stat()
        let ok = path.withCStringPreservingErrno { Darwin.fstatat(AT_FDCWD, $0, &status, AT_SYMLINK_NOFOLLOW_ANY) } == 0
            || path.withCStringPreservingErrno { Darwin.lstat($0, &status) } == 0
        guard ok else { return nil }
        return WorkspaceItemMutationExpectation(
            identity: DarwinFS.identity(from: status), kind: WorkspaceFileSystemItemKind(mode: status.st_mode)
        )
    }

    private static func failure(for error: Error) -> WorkspaceItemMutationFailure {
        if let failure = error as? WorkspaceItemMutationFailure { return failure }
        guard let anchored = error as? WorkspaceAnchoredFileSystemError else { return .unreadable }
        return switch anchored {
        case .missing: .sourceMissing
        case .changedIdentity: .sourceChanged
        case .namespaceChanged, .symbolicLink, .notRegularFile, .unstable: .namespaceChanged
        case .durabilityFailed: .durabilityFailed
        case .cancelled: .cancelled
        default: .unreadable
        }
    }
}
