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
        self.source = source
        self.expectation = expectation
        self.reason = reason
        self.stagingCleanupState = stagingCleanupState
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
        self.source = source
        self.expectation = expectation
        self.trashURL = trashURL
        self.stagingCleanupState = stagingCleanupState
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
        self.source = source
        self.expectation = expectation
        self.reason = reason
        self.recoveryLocation = recoveryLocation
        self.reportedTrashURL = reportedTrashURL
        self.stagingCleanupState = stagingCleanupState
        self.actualStagedExpectation = actualStagedExpectation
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

    public static func makeStagingPlan(
        for source: WorkspaceFileSystemLocation
    ) throws -> WorkspaceItemTrashStagingPlan {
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
            do {
                _ = try WorkspaceNoFollowItemInspector.inspect(at: directory)
            } catch WorkspaceAnchoredFileSystemError.missing {
                return WorkspaceItemTrashStagingPlan(
                    stagingLocation: stagingLoc, stagingDirectoryLocation: directory, rootParentExpectation: rootExp
                )
            }
        }
        throw WorkspaceItemMutationFailure.destinationExists
    }

    public static func stagingDirectory(
        containing stagedLocation: WorkspaceFileSystemLocation
    ) -> WorkspaceFileSystemLocation? {
        let components = stagedLocation.relativePath.splitOnPathSeparator()
        guard components.count == 2, isStagingDirectoryName(components[0]) else { return nil }
        return try? stagedLocation.rootAuthority.location(relativePath: String(components[0]))
    }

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

    public static func removeEmptyStagingDirectory(
        containing stagedLocation: WorkspaceFileSystemLocation
    ) -> WorkspaceTrashStagingCleanupState {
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

        let run = TrashRunContext(
            source: source,
            expectation: expectation,
            sourceParentExpectation: sourceParentExpectation,
            stagingPlan: stagingPlan
        )
        let staged: StagedTrashPreparation
        switch prepareAndStageForTrash(run) {
        case let .staged(prepared): staged = prepared
        case let .finished(outcome): return outcome
        }
        return await recycleStagedItem(staged, recycler: recycler)
    }
}
