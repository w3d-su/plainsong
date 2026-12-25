import Darwin
import Foundation
import WorkspaceCore

public enum WorkspaceTrashStagingCleanupState: Sendable, Equatable {
    case notCreated, removed
    case removalIndeterminate(WorkspaceFileSystemLocation)
}

public struct WorkspaceNotTrashedItem: Sendable, Equatable {
    public let source: WorkspaceFileSystemLocation
    public let expectation: WorkspaceItemMutationExpectation
    public let reason: WorkspaceItemMutationFailure
    public let stagingCleanupState: WorkspaceTrashStagingCleanupState

    public init(
        source: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation,
        reason: WorkspaceItemMutationFailure,
        stagingCleanupState: WorkspaceTrashStagingCleanupState
    ) {
        self.source = source; self.expectation = expectation
        self.reason = reason; self.stagingCleanupState = stagingCleanupState
    }
}

public struct WorkspaceTrashedItem: Sendable, Equatable {
    public let source: WorkspaceFileSystemLocation
    public let expectation: WorkspaceItemMutationExpectation
    public let trashURL: URL
    public let stagingCleanupState: WorkspaceTrashStagingCleanupState

    public init(
        source: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation,
        trashURL: URL,
        stagingCleanupState: WorkspaceTrashStagingCleanupState
    ) {
        self.source = source; self.expectation = expectation
        self.trashURL = trashURL; self.stagingCleanupState = stagingCleanupState
    }
}

public struct WorkspaceIndeterminateItemTrash: Sendable, Equatable {
    public let source: WorkspaceFileSystemLocation
    public let expectation: WorkspaceItemMutationExpectation
    public let reason: WorkspaceItemMutationFailure
    public let recoveryLocation: WorkspaceFileSystemLocation?
    public let reportedTrashURL: URL?
    public let stagingCleanupState: WorkspaceTrashStagingCleanupState
    public let actualStagedExpectation: WorkspaceItemMutationExpectation?

    public init(
        source: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation,
        reason: WorkspaceItemMutationFailure,
        recoveryLocation: WorkspaceFileSystemLocation?,
        reportedTrashURL: URL?,
        stagingCleanupState: WorkspaceTrashStagingCleanupState,
        actualStagedExpectation: WorkspaceItemMutationExpectation? = nil
    ) {
        self.source = source; self.expectation = expectation; self.reason = reason
        self.recoveryLocation = recoveryLocation; self.reportedTrashURL = reportedTrashURL
        self.stagingCleanupState = stagingCleanupState; self.actualStagedExpectation = actualStagedExpectation
    }
}

public enum WorkspaceItemTrashOutcome: Sendable, Equatable {
    case notTrashed(WorkspaceNotTrashedItem)
    case trashed(WorkspaceTrashedItem)
    case trashStateIndeterminate(WorkspaceIndeterminateItemTrash)
}

public struct WorkspaceItemTrashStagingPlan: Sendable, Hashable {
    public let stagingLocation: WorkspaceFileSystemLocation
    public let stagingDirectoryLocation: WorkspaceFileSystemLocation
    public let rootParentExpectation: WorkspaceItemMutationExpectation
}

public enum WorkspaceAnchoredItemTrasher {
    static let stagingDirectoryPrefix = ".plainsong-trash-"

    public static func makeStagingPlan(for source: WorkspaceFileSystemLocation) throws
        -> WorkspaceItemTrashStagingPlan
    {
        let rootAuthority = source.rootAuthority
        guard let leaf = source.relativePath.splitOnPathSeparator().last.map(String.init) else {
            throw WorkspaceItemMutationFailure.invalidName
        }
        let rootExp = rootAuthority.directoryMutationExpectation
        for _ in 0 ..< 16 {
            let name = stagingDirectoryPrefix + UUID().uuidString.lowercased()
            let directory = try rootAuthority.location(relativePath: name)
            let stagingLoc = try rootAuthority.location(relativePath: "\(name)/\(leaf)")
            guard try WorkspaceNoFollowItemInspector.inspectParent(of: directory) == rootExp else {
                throw WorkspaceItemMutationFailure.destinationChanged
            }
            do { _ = try WorkspaceNoFollowItemInspector.inspect(at: directory) } catch WorkspaceAnchoredFileSystemError
                .missing
            {
                return WorkspaceItemTrashStagingPlan(
                    stagingLocation: stagingLoc, stagingDirectoryLocation: directory, rootParentExpectation: rootExp
                )
            }
        }
        throw WorkspaceItemMutationFailure.destinationExists
    }

    public static func stagingDirectory(containing stagedLocation: WorkspaceFileSystemLocation)
        -> WorkspaceFileSystemLocation?
    {
        let components = stagedLocation.relativePath.splitOnPathSeparator()
        guard components.count == 2, isStagingDirectoryName(components[0]) else { return nil }
        return try? stagedLocation.rootAuthority.location(relativePath: String(components[0]))
    }

    public static func retainedStagedEntryLocation(for stagedLocation: WorkspaceFileSystemLocation) throws
        -> WorkspaceFileSystemLocation
    {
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

    public static func removeEmptyStagingDirectory(containing stagedLocation: WorkspaceFileSystemLocation)
        -> WorkspaceTrashStagingCleanupState
    {
        guard let directory = stagingDirectory(containing: stagedLocation) else { return .notCreated }
        return removeStagingDirectory(
            directory, stagedLocation: stagedLocation,
            rootParentExpectation: stagedLocation.rootAuthority.directoryMutationExpectation, expecting: nil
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

        let recycleRequest: WorkspaceItemRecycleRequest
        do {
            recycleRequest = try prepareRecycleRequest(
                source: source,
                expectation: expectation,
                stagingPlan: stagingPlan
            )
        } catch {
            return .notTrashed(.init(
                source: source,
                expectation: expectation,
                reason: failure(for: error),
                stagingCleanupState: .notCreated
            ))
        }

        let dirExp: WorkspaceItemMutationExpectation
        switch createStagingDirectory(for: stagingPlan) {
        case let .created(exp): dirExp = exp
        case let .notCreated(reason):
            return .notTrashed(.init(
                source: source,
                expectation: expectation,
                reason: reason,
                stagingCleanupState: .notCreated
            ))
        case let .createdButUnproven(exp, reason):
            return .notTrashed(.init(
                source: source, expectation: expectation, reason: reason,
                stagingCleanupState: removeStagingDirectory(
                    stagingPlan.stagingDirectoryLocation, stagedLocation: stagingPlan.stagingLocation,
                    rootParentExpectation: stagingPlan.rootParentExpectation, expecting: exp
                )
            ))
        case let .createdButUnidentified(cleanup, reason):
            return .notTrashed(.init(
                source: source,
                expectation: expectation,
                reason: reason,
                stagingCleanupState: cleanup
            ))
        }

        let stagedLocation = stagingPlan.stagingLocation
        let removeDir: () -> WorkspaceTrashStagingCleanupState = {
            removeStagingDirectory(
                stagingPlan.stagingDirectoryLocation, stagedLocation: stagedLocation,
                rootParentExpectation: stagingPlan.rootParentExpectation, expecting: dirExp
            )
        }

        switch WorkspaceAnchoredItemMutator.relocate(
            source, to: stagedLocation, expecting: expectation,
            sourceParentExpectation: sourceParentExpectation, destinationParentExpectation: dirExp,
            preparingCommit: { rel in
                guard try WorkspaceNoFollowItemInspector.inspect(at: rel.destination) == expectation else {
                    throw WorkspaceItemMutationFailure.sourceChanged
                }
            }
        ) {
        case let .notMoved(reason):
            return .notTrashed(.init(
                source: source,
                expectation: expectation,
                reason: reason,
                stagingCleanupState: removeDir()
            ))
        case let .movedButIndeterminate(indet):
            if retainedState(at: source, expecting: expectation) == .expected,
               (try? WorkspaceNoFollowItemInspector.inspectParent(of: source)) == sourceParentExpectation,
               retainedState(at: stagedLocation, expecting: expectation) == .missing
            {
                return .notTrashed(.init(
                    source: source,
                    expectation: expectation,
                    reason: indet.reason,
                    stagingCleanupState: removeDir()
                ))
            }
            return indeterminateOutcome(
                source: source, stagedLocation: stagedLocation, expectation: expectation, reason: indet.reason,
                reportedTrashURL: nil, actualStaged: indet.actualMovedExpectation, removeDir: removeDir
            )
        case .movedAndDurable:
            break
        }

        let stagedRequest = recycleRequest.retargeted(to: stagedLocation.fileURL)
        let mapping: [UUID: URL]
        do { mapping = try await recycler.recycle([stagedRequest]) } catch {
            return reconcilePostStage(
                source: source, stagedLocation: stagedLocation, expectation: expectation,
                reason: .recyclerFailed, reportedTrashURL: nil, removeDir: removeDir
            )
        }
        guard let trashURL = mapping[stagedRequest.id],
              noFollowExpectation(at: trashURL) == expectation,
              retainedState(at: stagedLocation, expecting: expectation) == .missing,
              retainedState(at: source, expecting: expectation) == .missing
        else {
            return reconcilePostStage(
                source: source, stagedLocation: stagedLocation, expectation: expectation,
                reason: .sourceChanged, reportedTrashURL: mapping[stagedRequest.id], removeDir: removeDir
            )
        }
        return .trashed(.init(
            source: source,
            expectation: expectation,
            trashURL: trashURL,
            stagingCleanupState: removeDir()
        ))
    }
}

private extension WorkspaceAnchoredItemTrasher {
    enum StagingDirCreation {
        case created(WorkspaceItemMutationExpectation)
        case notCreated(WorkspaceItemMutationFailure)
        case createdButUnproven(WorkspaceItemMutationExpectation, WorkspaceItemMutationFailure)
        case createdButUnidentified(WorkspaceTrashStagingCleanupState, WorkspaceItemMutationFailure)
    }

    enum RetainedState { case expected, missing, mismatch }

    static func isStagingDirectoryName(_ name: Substring) -> Bool {
        name
            .hasPrefix(stagingDirectoryPrefix) &&
            UUID(uuidString: String(name.dropFirst(stagingDirectoryPrefix.count))) != nil
    }

    static func prepareRecycleRequest(
        source: WorkspaceFileSystemLocation, expectation: WorkspaceItemMutationExpectation,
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

        guard retainedState(at: source, expecting: expectation) == .expected
        else { throw WorkspaceItemMutationFailure.sourceChanged }
        let request = try WorkspaceItemRecycleRequest(
            fileURL: source.fileURL,
            followSymlink: expectation.kind != .symbolicLink
        )
        guard try noFollowExpectation(at: request.resolvedFileURL()) == expectation,
              retainedState(at: source, expecting: expectation) == .expected
        else { throw WorkspaceItemMutationFailure.sourceChanged }
        return request
    }

    static func createStagingDirectory(for plan: WorkspaceItemTrashStagingPlan) -> StagingDirCreation {
        let dir = plan.stagingDirectoryLocation
        do {
            return try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: dir) {
                try WorkspaceAnchoredFileSystem.withAnchoredParent(at: dir, hooks: .production) { chain, parent, leaf in
                    try WorkspaceAnchoredFileSystem.validateDirectoryMutationExpectation(
                        parentDescriptor: parent,
                        expectation: plan.rootParentExpectation
                    )
                    try chain.validateNamespace()
                    guard leaf.withCStringPreservingErrno({ Darwin.mkdirat(parent, $0, 0o700) }) == 0 else {
                        return .notCreated(errno == EEXIST ? .destinationExists : .unreadable)
                    }
                    return WorkspaceAnchoredFileSystem.$ignoresInheritedTaskCancellation.withValue(true) {
                        let entry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
                        do { entry = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                            parentDescriptor: parent,
                            component: leaf
                        ) } catch WorkspaceAnchoredFileSystemError.missing {
                            return .createdButUnidentified(.removed, .namespaceChanged)
                        } catch {
                            return .createdButUnidentified(
                                .removalIndeterminate(plan.stagingLocation),
                                .namespaceChanged
                            )
                        }
                        guard entry.isDirectory else { return .createdButUnidentified(
                            .removalIndeterminate(plan.stagingLocation),
                            .namespaceChanged
                        ) }
                        do { try WorkspaceAnchoredFileSystem.syncDirectory(parent) } catch { return .createdButUnproven(
                            entry.mutationExpectation,
                            .durabilityFailed
                        ) }
                        do { try chain.validateNamespace() } catch { return .createdButUnproven(
                            entry.mutationExpectation,
                            .namespaceChanged
                        ) }
                        return .created(entry.mutationExpectation)
                    }
                }
            }
        } catch WorkspaceAnchoredFileSystemError.cancelled { return .notCreated(.cancelled) } catch {
            return .notCreated(error as? WorkspaceItemMutationFailure ?? .destinationChanged)
        }
    }

    static func removeStagingDirectory(
        _ directory: WorkspaceFileSystemLocation, stagedLocation: WorkspaceFileSystemLocation,
        rootParentExpectation: WorkspaceItemMutationExpectation, expecting dirExp: WorkspaceItemMutationExpectation?
    ) -> WorkspaceTrashStagingCleanupState {
        WorkspaceAnchoredFileSystem.$ignoresInheritedTaskCancellation.withValue(true) {
            guard retainedState(
                at: stagedLocation,
                expecting: WorkspaceItemMutationExpectation(identity: .init(device: 0, inode: 0), kind: .other)
            ) == .missing else {
                return .removalIndeterminate(stagedLocation)
            }
            let removed = (try? WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: directory) {
                try WorkspaceAnchoredFileSystem
                    .withAnchoredParent(at: directory, hooks: .production) { chain, parent, leaf in
                        try WorkspaceAnchoredFileSystem.validateDirectoryMutationExpectation(
                            parentDescriptor: parent,
                            expectation: rootParentExpectation
                        )
                        let entry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
                        do { entry = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                            parentDescriptor: parent,
                            component: leaf
                        ) } catch WorkspaceAnchoredFileSystemError.missing {
                            return true
                        }
                        guard entry.isDirectory,
                              dirExp.map({ $0 == entry.mutationExpectation }) ?? true else { return false }
                        try chain.validateNamespace()
                        let res = leaf.withCStringPreservingErrno { Darwin.unlinkat(parent, $0, AT_REMOVEDIR) }
                        guard res == 0 || errno == ENOENT else { return false }
                        try WorkspaceAnchoredFileSystem.syncDirectory(parent)
                        do { _ = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                            parentDescriptor: parent,
                            component: leaf
                        ); return false } catch WorkspaceAnchoredFileSystemError.missing {
                            return true
                        }
                    }
            }) ?? false
            return removed ? .removed : .removalIndeterminate(stagedLocation)
        }
    }

    static func reconcilePostStage(
        source: WorkspaceFileSystemLocation, stagedLocation: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation, reason: WorkspaceItemMutationFailure,
        reportedTrashURL: URL?, removeDir: () -> WorkspaceTrashStagingCleanupState
    ) -> WorkspaceItemTrashOutcome {
        if retainedState(at: source, expecting: expectation) == .expected,
           retainedState(at: stagedLocation, expecting: expectation) == .missing
        {
            return .notTrashed(.init(
                source: source,
                expectation: expectation,
                reason: reason,
                stagingCleanupState: removeDir()
            ))
        }
        let actual = (try? WorkspaceNoFollowItemInspector.inspect(at: stagedLocation))
            .flatMap { $0 == expectation ? nil : $0 }
        let effectiveTrash = retainedState(at: stagedLocation, expecting: expectation) == .expected ? nil :
            reportedTrashURL
        return indeterminateOutcome(
            source: source, stagedLocation: stagedLocation, expectation: expectation, reason: reason,
            reportedTrashURL: effectiveTrash, actualStaged: actual, removeDir: removeDir
        )
    }

    static func indeterminateOutcome(
        source: WorkspaceFileSystemLocation, stagedLocation: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation, reason: WorkspaceItemMutationFailure,
        reportedTrashURL: URL?, actualStaged: WorkspaceItemMutationExpectation?,
        removeDir: () -> WorkspaceTrashStagingCleanupState
    ) -> WorkspaceItemTrashOutcome {
        let recovery = [source, stagedLocation].first { retainedState(at: $0, expecting: expectation) == .expected }
        let cleanup: WorkspaceTrashStagingCleanupState = recovery == stagedLocation ?
            .removalIndeterminate(stagedLocation) : removeDir()
        return .trashStateIndeterminate(.init(
            source: source, expectation: expectation, reason: reason, recoveryLocation: recovery,
            reportedTrashURL: reportedTrashURL, stagingCleanupState: cleanup, actualStagedExpectation: actualStaged
        ))
    }

    static func retainedState(at loc: WorkspaceFileSystemLocation,
                              expecting exp: WorkspaceItemMutationExpectation) -> RetainedState
    {
        do { return try WorkspaceNoFollowItemInspector.inspect(at: loc) == exp ? .expected : .mismatch
        } catch WorkspaceAnchoredFileSystemError.missing {
            return .missing
        } catch { return .mismatch }
    }

    static func noFollowExpectation(at url: URL) -> WorkspaceItemMutationExpectation? {
        guard let path = try? WorkspaceLiteralFileURL.absolutePath(of: url) else { return nil }
        var status = stat()
        let ok = path.withCStringPreservingErrno { Darwin.fstatat(AT_FDCWD, $0, &status, AT_SYMLINK_NOFOLLOW_ANY) } == 0
            || path.withCStringPreservingErrno { Darwin.lstat($0, &status) } == 0
        guard ok else { return nil }
        return WorkspaceItemMutationExpectation(
            identity: DarwinFS.identity(from: status), kind: WorkspaceFileSystemItemKind(mode: status.st_mode)
        )
    }

    static func failure(for error: Error) -> WorkspaceItemMutationFailure {
        if let f = error as? WorkspaceItemMutationFailure { return f }
        guard let a = error as? WorkspaceAnchoredFileSystemError else { return .unreadable }
        return switch a {
        case .missing: .sourceMissing
        case .changedIdentity: .sourceChanged
        case .namespaceChanged, .symbolicLink, .notRegularFile, .unstable: .namespaceChanged
        case .durabilityFailed: .durabilityFailed
        case .cancelled: .cancelled
        default: .unreadable
        }
    }
}
