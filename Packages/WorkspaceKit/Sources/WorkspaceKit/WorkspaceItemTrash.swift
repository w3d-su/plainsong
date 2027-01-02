import Darwin
import Foundation
import WorkspaceCore

public enum WorkspaceAnchoredItemTrasher {
    static let stagingDirectoryPrefix = ".plainsong-trash-"

    public static func makeStagingPlan(for source: WorkspaceFileSystemLocation) throws
        -> WorkspaceItemTrashStagingPlan
    {
        guard let leaf = source.relativePath.splitOnPathSeparator().last.map(String.init) else {
            throw WorkspaceItemMutationFailure.invalidName
        }
        let dir = try WorkspaceStagingLocationFactory.makeUniqueRootStagingLocation(
            rootAuthority: source.rootAuthority, prefix: stagingDirectoryPrefix, exactCheck: false
        )
        return try WorkspaceItemTrashStagingPlan(
            stagingLocation: source.rootAuthority.location(relativePath: "\(dir.relativePath)/\(leaf)"),
            stagingDirectoryLocation: dir,
            rootParentExpectation: source.rootAuthority.directoryMutationExpectation
        )
    }

    /// The hidden root-level staging directory that holds `stagedLocation`, or `nil` when the
    /// location is not a staged entry inside one. Journals written before 2026-12-02 staged
    /// the entry itself at the root-level name; those have no directory to clean up.
    public static func stagingDirectory(
        containing stagedLocation: WorkspaceFileSystemLocation
    ) -> WorkspaceFileSystemLocation? {
        let comps = stagedLocation.relativePath.splitOnPathSeparator()
        guard comps.count == 2, isStagingDirectoryName(comps[0]) else { return nil }
        return try? stagedLocation.rootAuthority.location(relativePath: String(comps[0]))
    }

    /// Recovery's retained source for an entry still in its staging directory.
    ///
    /// `WorkspaceAnchoredItemMutator.restoreIndeterminateRelocation` accepts only a leaf of
    /// its own root authority. This captures the staging directory reached through the
    /// workspace root's anchored walk and returns the staged leaf under it. A root-level
    /// location (the earlier single-entry layout) is returned unchanged.
    public static func retainedStagedEntryLocation(
        for stagedLocation: WorkspaceFileSystemLocation
    ) throws -> WorkspaceFileSystemLocation {
        guard let directory = stagingDirectory(containing: stagedLocation),
              let leaf = stagedLocation.relativePath.splitOnPathSeparator().last
        else { return stagedLocation }
        let anchoredDir = try WorkspaceNoFollowItemInspector.inspectParent(of: stagedLocation)
        let authority = try WorkspaceFileSystemRootAuthority(
            rootURL: directory.fileURL, securityScopedURL: stagedLocation.securityScopedURL
        )
        let canonicalRel = WorkspaceLiteralFileURL.relativePath(
            of: authority.canonicalRootURL.path(percentEncoded: false),
            containedIn: stagedLocation.rootAuthority.canonicalRootURL.path(percentEncoded: false)
        )
        guard authority.directoryMutationExpectation == anchoredDir,
              canonicalRel?.utf8.elementsEqual(directory.relativePath.utf8) == true,
              try WorkspaceNoFollowItemInspector.inspectParent(of: stagedLocation) == anchoredDir
        else { throw WorkspaceItemMutationFailure.sourceChanged }
        return try authority.location(relativePath: String(leaf))
    }

    /// Removes the emptied staging directory that held `stagedLocation` once recovery has
    /// proven where the item is. Only an empty directory can be removed, and nothing is
    /// removed while the staged slot may still hold an entry.
    public static func removeEmptyStagingDirectory(
        containing stagedLocation: WorkspaceFileSystemLocation
    ) -> WorkspaceTrashStagingCleanupState {
        guard let directory = stagingDirectory(containing: stagedLocation) else { return .notCreated }
        return removeStagingDir(
            directory, stagedLoc: stagedLocation,
            rootExp: stagedLocation.rootAuthority.directoryMutationExpectation, expecting: nil
        )
    }

    public static func trash(
        _ source: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        stagingPlan: WorkspaceItemTrashStagingPlan,
        recycler: any WorkspaceItemRecycling
    ) async -> WorkspaceItemTrashOutcome {
        let scope = SecurityScopedAccess.startAccessing(source.securityScopedURL)
        defer { scope.stop() }
        let runner = TrashRunner(
            source: source, expectation: expectation,
            sourceParentExpectation: sourceParentExpectation, plan: stagingPlan
        )
        return await runner.run(using: recycler)
    }

    static func isStagingDirectoryName(_ name: Substring) -> Bool {
        name
            .hasPrefix(stagingDirectoryPrefix) &&
            UUID(uuidString: String(name.dropFirst(stagingDirectoryPrefix.count))) != nil
    }

    static func removeStagingDir(
        _ directory: WorkspaceFileSystemLocation, stagedLoc: WorkspaceFileSystemLocation,
        rootExp: WorkspaceItemMutationExpectation, expecting dirExp: WorkspaceItemMutationExpectation?
    ) -> WorkspaceTrashStagingCleanupState {
        WorkspaceAnchoredFileSystem.$ignoresInheritedTaskCancellation.withValue(true) {
            guard retainedState(at: stagedLoc, expecting: .init(identity: .init(device: 0, inode: 0), kind: .other)) ==
                .missing
            else { return .removalIndeterminate(stagedLoc) }
            let removed = (try? WorkspaceAnchoredFileSystem.withScopedParent(at: directory) { chain, parent, leaf in
                try WorkspaceAnchoredFileSystem.validateDirectoryExpectation(parent, rootExp)
                let entry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
                do {
                    entry = try WorkspaceAnchoredFileSystem.entryIdentity(parent, leaf)
                } catch WorkspaceAnchoredFileSystemError.missing {
                    return true
                }
                guard entry.isDirectory, dirExp.map({ $0 == entry.mutationExpectation }) ?? true else { return false }
                try chain.validateNamespace()
                guard DarwinFS.unlinkat(parent, leaf, flags: AT_REMOVEDIR) == 0 || errno == ENOENT else { return false }
                try WorkspaceAnchoredFileSystem.syncDirectory(parent)
                do {
                    _ = try WorkspaceAnchoredFileSystem.entryIdentity(parent, leaf)
                    return false
                } catch WorkspaceAnchoredFileSystemError.missing {
                    return true
                }
            }) ?? false
            return removed ? .removed : .removalIndeterminate(stagedLoc)
        }
    }

    enum RetainedState { case expected, missing, mismatch }

    static func retainedState(at loc: WorkspaceFileSystemLocation,
                              expecting exp: WorkspaceItemMutationExpectation) -> RetainedState
    {
        do {
            return try WorkspaceNoFollowItemInspector.inspect(at: loc) == exp ? .expected : .mismatch
        } catch WorkspaceAnchoredFileSystemError.missing {
            return .missing
        } catch { return .mismatch }
    }
}

private struct TrashRunner {
    struct DirError: Error {
        let reason: WorkspaceItemMutationFailure
        let expectation: WorkspaceItemMutationExpectation?
        let cleanup: WorkspaceTrashStagingCleanupState?
    }

    let source: WorkspaceFileSystemLocation
    let expectation: WorkspaceItemMutationExpectation
    let sourceParentExpectation: WorkspaceItemMutationExpectation
    let plan: WorkspaceItemTrashStagingPlan
    var stagedLoc: WorkspaceFileSystemLocation {
        plan.stagingLocation
    }

    func run(using recycler: any WorkspaceItemRecycling) async -> WorkspaceItemTrashOutcome {
        let request: WorkspaceItemRecycleRequest
        do { request = try prepareRequest() } catch { return notTrashed(
            .from(error, missingAs: .sourceMissing),
            .notCreated
        ) }

        let dirExp: WorkspaceItemMutationExpectation
        switch createStagingDir() {
        case let .success(exp): dirExp = exp
        case let .failure(err):
            let cleanup = err.cleanup ?? err.expectation.map { removeDir(expecting: $0) } ?? .notCreated
            return notTrashed(err.reason, cleanup)
        }
        if let early = relocateIntoStaging(dirExp: dirExp) { return early }
        return await recycle(request: request, dirExp: dirExp, recycler: recycler)
    }

    private func relocateIntoStaging(dirExp: WorkspaceItemMutationExpectation) -> WorkspaceItemTrashOutcome? {
        switch WorkspaceAnchoredItemMutator.relocate(
            source, to: stagedLoc, expecting: expectation,
            sourceParentExpectation: sourceParentExpectation, destinationParentExpectation: dirExp,
            preparingCommit: { rel in
                guard try WorkspaceNoFollowItemInspector.inspect(at: rel.destination) == expectation else {
                    throw WorkspaceItemMutationFailure.sourceChanged
                }
            }
        ) {
        case let .notMoved(reason): return notTrashed(reason, removeDir(expecting: dirExp))
        case let .movedButIndeterminate(indet):
            if WorkspaceAnchoredItemTrasher.retainedState(at: source, expecting: expectation) == .expected,
               (try? WorkspaceNoFollowItemInspector.inspectParent(of: source)) == sourceParentExpectation,
               WorkspaceAnchoredItemTrasher.retainedState(at: stagedLoc, expecting: expectation) == .missing
            { return notTrashed(indet.reason, removeDir(expecting: dirExp)) }
            return indeterminate(
                indet.reason,
                dirExp: dirExp,
                reportedTrashURL: nil,
                actualStaged: indet.actualMovedExpectation
            )
        case .movedAndDurable: return nil
        }
    }

    private func recycle(
        request: WorkspaceItemRecycleRequest, dirExp: WorkspaceItemMutationExpectation,
        recycler: any WorkspaceItemRecycling
    ) async -> WorkspaceItemTrashOutcome {
        func reconcile(_ reason: WorkspaceItemMutationFailure, _ reportedURL: URL?) -> WorkspaceItemTrashOutcome {
            if WorkspaceAnchoredItemTrasher.retainedState(at: source, expecting: expectation) == .expected,
               WorkspaceAnchoredItemTrasher.retainedState(at: stagedLoc, expecting: expectation) == .missing
            { return notTrashed(reason, removeDir(expecting: dirExp)) }
            let actual = (try? WorkspaceNoFollowItemInspector.inspect(at: stagedLoc))
                .flatMap { $0 == expectation ? nil : $0 }
            let effective = WorkspaceAnchoredItemTrasher
                .retainedState(at: stagedLoc, expecting: expectation) == .expected
                ? nil : reportedURL
            return indeterminate(reason, dirExp: dirExp, reportedTrashURL: effective, actualStaged: actual)
        }
        let req = request.retargeted(to: stagedLoc.fileURL)
        let mapping: [UUID: URL]
        do { mapping = try await recycler.recycle([req]) } catch { return reconcile(.recyclerFailed, nil) }
        guard let trashURL = mapping[req.id],
              noFollowExpectation(at: trashURL) == expectation,
              WorkspaceAnchoredItemTrasher.retainedState(at: stagedLoc, expecting: expectation) == .missing,
              WorkspaceAnchoredItemTrasher.retainedState(at: source, expecting: expectation) == .missing
        else { return reconcile(.sourceChanged, mapping[req.id]) }
        return .trashed(.init(
            source: source, expectation: expectation, trashURL: trashURL,
            stagingCleanupState: removeDir(expecting: dirExp)
        ))
    }

    private func prepareRequest() throws -> WorkspaceItemRecycleRequest {
        let dir = plan.stagingDirectoryLocation
        guard dir.rootAuthority == source.rootAuthority, stagedLoc.rootAuthority == source.rootAuthority else {
            throw WorkspaceItemMutationFailure.differentRootAuthority
        }
        guard plan.rootParentExpectation == dir.rootAuthority.directoryMutationExpectation,
              let leaf = source.relativePath.splitOnPathSeparator().last,
              !dir.relativePath.containsPathSeparator,
              WorkspaceAnchoredItemTrasher.isStagingDirectoryName(Substring(dir.relativePath)),
              stagedLoc.relativePath.utf8.elementsEqual("\(dir.relativePath)/\(leaf)".utf8),
              try WorkspaceNoFollowItemInspector.inspectParent(of: dir) == plan.rootParentExpectation
        else { throw WorkspaceItemMutationFailure.destinationChanged }

        guard WorkspaceAnchoredItemTrasher.retainedState(at: source, expecting: expectation) == .expected else {
            throw WorkspaceItemMutationFailure.sourceChanged
        }
        let req = try WorkspaceItemRecycleRequest(fileURL: source.fileURL)
        guard try noFollowExpectation(at: req.resolvedFileURL()) == expectation,
              WorkspaceAnchoredItemTrasher.retainedState(at: source, expecting: expectation) == .expected
        else { throw WorkspaceItemMutationFailure.sourceChanged }
        return req
    }

    private func createStagingDir() -> Result<WorkspaceItemMutationExpectation, DirError> {
        let dir = plan.stagingDirectoryLocation
        do {
            return try WorkspaceAnchoredFileSystem.withScopedParent(at: dir) { chain, parent, leaf in
                try WorkspaceAnchoredFileSystem.validateDirectoryExpectation(parent, plan.rootParentExpectation)
                try chain.validateNamespace()
                guard leaf.withCStringPreservingErrno({ Darwin.mkdirat(parent, $0, 0o700) }) == 0 else {
                    return .failure(.init(
                        reason: errno == EEXIST ? .destinationExists : .unreadable,
                        expectation: nil,
                        cleanup: nil
                    ))
                }
                return verifyCreatedDir(chain, parent, leaf)
            }
        } catch WorkspaceAnchoredFileSystemError.cancelled {
            return .failure(.init(reason: .cancelled, expectation: nil, cleanup: nil))
        } catch {
            return .failure(.init(
                reason: error as? WorkspaceItemMutationFailure ?? .destinationChanged,
                expectation: nil,
                cleanup: nil
            ))
        }
    }

    private func verifyCreatedDir(
        _ chain: WorkspaceAnchoredFileSystem.DirectoryDescriptorChain, _ parent: Int32, _ leaf: String
    ) -> Result<WorkspaceItemMutationExpectation, DirError> {
        WorkspaceAnchoredFileSystem.$ignoresInheritedTaskCancellation.withValue(true) {
            let entry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
            do {
                entry = try WorkspaceAnchoredFileSystem.entryIdentity(parent, leaf)
            } catch WorkspaceAnchoredFileSystemError.missing {
                return .failure(.init(reason: .namespaceChanged, expectation: nil, cleanup: .removed))
            } catch {
                return .failure(.init(
                    reason: .namespaceChanged,
                    expectation: nil,
                    cleanup: .removalIndeterminate(stagedLoc)
                ))
            }
            guard entry.isDirectory else {
                return .failure(.init(
                    reason: .namespaceChanged,
                    expectation: nil,
                    cleanup: .removalIndeterminate(stagedLoc)
                ))
            }
            do { try WorkspaceAnchoredFileSystem.syncDirectory(parent) } catch {
                return .failure(.init(reason: .durabilityFailed, expectation: entry.mutationExpectation, cleanup: nil))
            }
            do { try chain.validateNamespace() } catch {
                return .failure(.init(reason: .namespaceChanged, expectation: entry.mutationExpectation, cleanup: nil))
            }
            return .success(entry.mutationExpectation)
        }
    }

    private func removeDir(expecting dirExp: WorkspaceItemMutationExpectation) -> WorkspaceTrashStagingCleanupState {
        WorkspaceAnchoredItemTrasher.removeStagingDir(
            plan.stagingDirectoryLocation, stagedLoc: stagedLoc, rootExp: plan.rootParentExpectation, expecting: dirExp
        )
    }

    private func notTrashed(_ reason: WorkspaceItemMutationFailure,
                            _ cleanup: WorkspaceTrashStagingCleanupState) -> WorkspaceItemTrashOutcome
    {
        .notTrashed(.init(source: source, expectation: expectation, reason: reason, stagingCleanupState: cleanup))
    }

    private func indeterminate(
        _ reason: WorkspaceItemMutationFailure, dirExp: WorkspaceItemMutationExpectation,
        reportedTrashURL: URL?, actualStaged: WorkspaceItemMutationExpectation?
    ) -> WorkspaceItemTrashOutcome {
        let recovery = [source, stagedLoc].first {
            WorkspaceAnchoredItemTrasher.retainedState(at: $0, expecting: expectation) == .expected
        }
        let cleanup: WorkspaceTrashStagingCleanupState = recovery == stagedLoc
            ? .removalIndeterminate(stagedLoc)
            : removeDir(expecting: dirExp)
        return .trashStateIndeterminate(.init(
            source: source, expectation: expectation, reason: reason, recoveryLocation: recovery,
            reportedTrashURL: reportedTrashURL, stagingCleanupState: cleanup, actualStagedExpectation: actualStaged
        ))
    }

    private func noFollowExpectation(at url: URL) -> WorkspaceItemMutationExpectation? {
        guard let path = try? WorkspaceLiteralFileURL.absolutePath(of: url) else { return nil }
        var st = stat()
        let ok = path.withCStringPreservingErrno { Darwin.fstatat(AT_FDCWD, $0, &st, AT_SYMLINK_NOFOLLOW_ANY) } == 0
            || path.withCStringPreservingErrno { Darwin.lstat($0, &st) } == 0
        return ok
            ? .init(identity: DarwinFS.identity(from: st), kind: WorkspaceFileSystemItemKind(mode: st.st_mode))
            : nil
    }
}
