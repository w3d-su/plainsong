import Darwin
import Foundation

public enum WorkspaceFileSystemItemKind: String, Codable, Sendable, Hashable {
    case regularFile, directory, symbolicLink, other

    init(mode: mode_t) {
        switch mode & S_IFMT {
        case S_IFREG: self = .regularFile
        case S_IFDIR: self = .directory
        case S_IFLNK: self = .symbolicLink
        default: self = .other
        }
    }
}

public struct WorkspaceItemMutationExpectation: Sendable, Hashable {
    public let identity: WorkspaceFileSystemIdentity
    public let kind: WorkspaceFileSystemItemKind
    public init(identity: WorkspaceFileSystemIdentity, kind: WorkspaceFileSystemItemKind) {
        self.identity = identity; self.kind = kind
    }
}

public enum WorkspaceItemMutationFailure: String, Codable, Error, Sendable, Equatable {
    case invalidName, differentRootAuthority, sourceMissing, sourceChanged
    case destinationChanged, destinationExists, destinationInsideSource
    case namespaceChanged, crossDevice, unreadable, commitPreparationFailed
    case durabilityFailed, recyclerFailed, rollbackFailed, cancelled

    static func from(
        _ error: Error, missingAs: Self = .namespaceChanged, changedIdentityAs: Self = .sourceChanged,
        namespaceAs: Self = .namespaceChanged, cleanupFailedAs: Self = .unreadable
    ) -> Self {
        if let failure = error as? Self { return failure }
        guard let anchored = error as? WorkspaceAnchoredFileSystemError else { return .unreadable }
        return switch anchored {
        case .missing: missingAs
        case .changedIdentity: changedIdentityAs
        case .namespaceChanged, .symbolicLink, .notRegularFile, .unstable: namespaceAs
        case .durabilityFailed: .durabilityFailed
        case .cleanupFailed: cleanupFailedAs
        case .cancelled: .cancelled
        default: .unreadable
        }
    }

    static func fromErrno(_ code: Int32, missingAs: Self) -> Self {
        switch code {
        case EEXIST, ENOTEMPTY: .destinationExists
        case ENOENT, ENOTDIR, ELOOP: missingAs
        case EXDEV: .crossDevice
        default: .unreadable
        }
    }
}

public struct WorkspaceItemRelocation: Sendable, Equatable {
    public let source: WorkspaceFileSystemLocation
    public let destination: WorkspaceFileSystemLocation
    public let expectation: WorkspaceItemMutationExpectation
    public init(
        source: WorkspaceFileSystemLocation, destination: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation
    ) {
        self.source = source; self.destination = destination; self.expectation = expectation
    }
}

public struct WorkspaceIndeterminateItemMutation<Prepared> {
    public let relocation: WorkspaceItemRelocation
    public let reason: WorkspaceItemMutationFailure
    public let preparedCommit: Prepared?
    public let actualMovedExpectation: WorkspaceItemMutationExpectation?
    public init(
        relocation: WorkspaceItemRelocation, reason: WorkspaceItemMutationFailure,
        preparedCommit: Prepared?, actualMovedExpectation: WorkspaceItemMutationExpectation? = nil
    ) {
        self.relocation = relocation; self.reason = reason
        self.preparedCommit = preparedCommit; self.actualMovedExpectation = actualMovedExpectation
    }
}

public enum WorkspaceItemMutationOutcome<Prepared> {
    case notMoved(WorkspaceItemMutationFailure)
    case movedAndDurable(relocation: WorkspaceItemRelocation, preparedCommit: Prepared)
    case movedButIndeterminate(WorkspaceIndeterminateItemMutation<Prepared>)
}

public enum WorkspaceItemCreationRecoveryState: Sendable, Equatable {
    case none, unknown
    case retained(WorkspaceFileSystemLocation), removalIndeterminate(WorkspaceFileSystemLocation)

    public var location: WorkspaceFileSystemLocation? {
        switch self {
        case .none, .unknown: nil
        case let .retained(loc), let .removalIndeterminate(loc): loc
        }
    }
}

public struct WorkspaceCreatedItem: Sendable, Equatable {
    public let location: WorkspaceFileSystemLocation
    public let expectation: WorkspaceItemMutationExpectation
    public init(location: WorkspaceFileSystemLocation, expectation: WorkspaceItemMutationExpectation) {
        self.location = location; self.expectation = expectation
    }
}

public struct WorkspaceIndeterminateItemCreation: Sendable, Equatable {
    public let destination: WorkspaceFileSystemLocation
    public let reason: WorkspaceItemMutationFailure
    public let recoveryState: WorkspaceItemCreationRecoveryState
    public let createdExpectation: WorkspaceItemMutationExpectation?
    public let recoveryExpectation: WorkspaceItemMutationExpectation?
    public let publicationSource: WorkspaceFileSystemLocation?
    public let actualPublishedExpectation: WorkspaceItemMutationExpectation?

    public init(
        destination: WorkspaceFileSystemLocation, reason: WorkspaceItemMutationFailure,
        recoveryState: WorkspaceItemCreationRecoveryState,
        createdExpectation: WorkspaceItemMutationExpectation? = nil,
        recoveryExpectation: WorkspaceItemMutationExpectation? = nil,
        publicationSource: WorkspaceFileSystemLocation? = nil,
        actualPublishedExpectation: WorkspaceItemMutationExpectation? = nil
    ) {
        self.destination = destination; self.reason = reason; self.recoveryState = recoveryState
        self.createdExpectation = createdExpectation; self.recoveryExpectation = recoveryExpectation
        self.publicationSource = publicationSource; self.actualPublishedExpectation = actualPublishedExpectation
    }
}

public enum WorkspaceItemCreationOutcome: Sendable, Equatable {
    case notCreated(WorkspaceItemMutationFailure)
    case createdAndDurable(WorkspaceCreatedItem)
    case creationStateIndeterminate(WorkspaceIndeterminateItemCreation)
}

public enum WorkspaceItemCreationPlanKind: Sendable, Equatable { case file, folder }

public struct WorkspaceItemCreationPlan: Sendable, Equatable {
    public let kind: WorkspaceItemCreationPlanKind
    public let destination: WorkspaceFileSystemLocation
    public let parentExpectation: WorkspaceItemMutationExpectation
    public let stagingLocation: WorkspaceFileSystemLocation?
}

public struct WorkspacePreparedItemCreationArtifact: Sendable, Equatable {
    public let location: WorkspaceFileSystemLocation
    public let expectation: WorkspaceItemMutationExpectation
    public init(location: WorkspaceFileSystemLocation, expectation: WorkspaceItemMutationExpectation) {
        self.location = location; self.expectation = expectation
    }
}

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
        source: WorkspaceFileSystemLocation, expectation: WorkspaceItemMutationExpectation,
        reason: WorkspaceItemMutationFailure, stagingCleanupState: WorkspaceTrashStagingCleanupState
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
        source: WorkspaceFileSystemLocation, expectation: WorkspaceItemMutationExpectation,
        trashURL: URL, stagingCleanupState: WorkspaceTrashStagingCleanupState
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
        source: WorkspaceFileSystemLocation, expectation: WorkspaceItemMutationExpectation,
        reason: WorkspaceItemMutationFailure, recoveryLocation: WorkspaceFileSystemLocation?,
        reportedTrashURL: URL?, stagingCleanupState: WorkspaceTrashStagingCleanupState,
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

extension WorkspaceAnchoredFileSystem.DirectoryEntryIdentity {
    var mutationExpectation: WorkspaceItemMutationExpectation {
        WorkspaceItemMutationExpectation(identity: identity, kind: WorkspaceFileSystemItemKind(mode: fileType))
    }
}

enum WorkspaceStagingLocationFactory {
    static func makeUniqueRootStagingLocation(
        rootAuthority: WorkspaceFileSystemRootAuthority, prefix: String,
        excluding destination: WorkspaceFileSystemLocation? = nil, exactCheck: Bool
    ) throws -> WorkspaceFileSystemLocation {
        let rootExp = rootAuthority.directoryMutationExpectation
        for _ in 0 ..< 16 {
            let loc = try rootAuthority.location(relativePath: prefix + UUID().uuidString.lowercased())
            guard loc != destination else { continue }
            guard try WorkspaceNoFollowItemInspector.inspectParent(of: loc) == rootExp else {
                throw WorkspaceItemMutationFailure.destinationChanged
            }
            do {
                _ = try exactCheck
                    ? WorkspaceNoFollowItemInspector.inspectExact(at: loc)
                    : WorkspaceNoFollowItemInspector.inspect(at: loc)
            } catch WorkspaceAnchoredFileSystemError.missing {
                return loc
            }
        }
        throw WorkspaceItemMutationFailure.destinationExists
    }
}
