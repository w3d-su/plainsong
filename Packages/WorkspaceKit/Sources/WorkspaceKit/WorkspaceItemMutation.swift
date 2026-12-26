import Darwin
import Foundation
import WorkspaceCore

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
        self.identity = identity
        self.kind = kind
    }
}

public enum WorkspaceItemMutationFailure: String, Codable, Error, Sendable, Equatable {
    case invalidName, differentRootAuthority, sourceMissing, sourceChanged
    case destinationChanged, destinationExists, destinationInsideSource
    case namespaceChanged, crossDevice, unreadable, commitPreparationFailed
    case durabilityFailed, recyclerFailed, rollbackFailed, cancelled
}

public struct WorkspaceItemRelocation: Sendable, Equatable {
    public let source: WorkspaceFileSystemLocation
    public let destination: WorkspaceFileSystemLocation
    public let expectation: WorkspaceItemMutationExpectation

    public init(
        source: WorkspaceFileSystemLocation,
        destination: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation
    ) {
        self.source = source
        self.destination = destination
        self.expectation = expectation
    }
}

public struct WorkspaceIndeterminateItemMutation<Prepared> {
    public let relocation: WorkspaceItemRelocation
    public let reason: WorkspaceItemMutationFailure
    public let preparedCommit: Prepared?
    public let actualMovedExpectation: WorkspaceItemMutationExpectation?

    public init(
        relocation: WorkspaceItemRelocation,
        reason: WorkspaceItemMutationFailure,
        preparedCommit: Prepared?,
        actualMovedExpectation: WorkspaceItemMutationExpectation? = nil
    ) {
        self.relocation = relocation
        self.reason = reason
        self.preparedCommit = preparedCommit
        self.actualMovedExpectation = actualMovedExpectation
    }
}

public enum WorkspaceItemMutationOutcome<Prepared> {
    case notMoved(WorkspaceItemMutationFailure)
    case movedAndDurable(relocation: WorkspaceItemRelocation, preparedCommit: Prepared)
    case movedButIndeterminate(WorkspaceIndeterminateItemMutation<Prepared>)
}

public enum WorkspaceNoFollowItemInspector {
    public static func inspect(at location: WorkspaceFileSystemLocation) throws -> WorkspaceItemMutationExpectation {
        try inspectEntry(at: location, exact: false)
    }

    public static func inspectExact(
        at location: WorkspaceFileSystemLocation
    ) throws -> WorkspaceItemMutationExpectation {
        try inspectEntry(at: location, exact: true)
    }

    public static func inspectParent(
        of location: WorkspaceFileSystemLocation
    ) throws -> WorkspaceItemMutationExpectation {
        try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: location) {
            try WorkspaceAnchoredFileSystem.withAnchoredParent(at: location, hooks: .production) { chain, parent, _ in
                let identity = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(parent)
                try chain.validateNamespace()
                return WorkspaceItemMutationExpectation(identity: identity, kind: .directory)
            }
        }
    }

    public static func parentIsCaseSensitive(of location: WorkspaceFileSystemLocation) throws -> Bool {
        try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: location) {
            try WorkspaceAnchoredFileSystem.withAnchoredParent(at: location, hooks: .production) { chain, parent, _ in
                let caseSensitive = try WorkspaceAnchoredFileSystem.directoryIsCaseSensitive(parent)
                try chain.validateNamespace()
                return caseSensitive
            }
        }
    }

    public static func rootIsCaseSensitive(of location: WorkspaceFileSystemLocation) throws -> Bool {
        try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: location) {
            try location.rootAuthority.withRetainedRootDescriptor {
                try WorkspaceAnchoredFileSystem.directoryIsCaseSensitive($0)
            }
        }
    }

    private static func inspectEntry(
        at location: WorkspaceFileSystemLocation,
        exact: Bool
    ) throws -> WorkspaceItemMutationExpectation {
        try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: location) {
            try WorkspaceAnchoredFileSystem
                .withAnchoredParent(at: location, hooks: .production) { chain, parent, leaf in
                    let entry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
                    if exact {
                        guard let matched = try WorkspaceAnchoredFileSystem.exactDirectoryEntry(
                            parentDescriptor: parent, leaf: leaf
                        ) else { throw WorkspaceAnchoredFileSystemError.missing }
                        entry = matched
                    } else {
                        entry = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                            parentDescriptor: parent,
                            component: leaf
                        )
                    }
                    try chain.validateNamespace()
                    try WorkspaceAnchoredFileSystem.validateNameStillReferencesEntry(
                        parentDescriptor: parent, leaf: leaf, entry: entry
                    )
                    return entry.mutationExpectation
                }
        }
    }
}

enum WorkspaceItemMutationEvent: Equatable {
    case willRename, didRename, willPrepareCommit, willSyncDestinationParent, willSyncSourceParent
}

struct WorkspaceItemMutationHooks {
    static let production = WorkspaceItemMutationHooks()
    let eventHandler: (@Sendable (WorkspaceItemMutationEvent) -> Void)?
    let injectedFailure: (@Sendable (WorkspaceItemMutationEvent) -> WorkspaceItemMutationFailure?)?

    init(
        eventHandler: (@Sendable (WorkspaceItemMutationEvent) -> Void)? = nil,
        injectedFailure: (@Sendable (WorkspaceItemMutationEvent) -> WorkspaceItemMutationFailure?)? = nil
    ) {
        self.eventHandler = eventHandler
        self.injectedFailure = injectedFailure
    }

    func emit(_ event: WorkspaceItemMutationEvent) {
        eventHandler?(event)
    }

    func check(_ event: WorkspaceItemMutationEvent) throws {
        emit(event)
        if let failure = injectedFailure?(event) { throw failure }
    }
}

public enum WorkspaceAnchoredItemMutator {
    // swiftlint:disable:next function_parameter_count
    public static func relocate<Prepared>(
        _ source: WorkspaceFileSystemLocation,
        to destination: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation,
        preparingCommit: (WorkspaceItemRelocation) throws -> Prepared
    ) -> WorkspaceItemMutationOutcome<Prepared> {
        relocate(
            source, to: destination, expecting: expectation,
            sourceParentExpectation: sourceParentExpectation,
            destinationParentExpectation: destinationParentExpectation,
            preparingCommit: preparingCommit, hooks: .production
        )
    }

    // swiftlint:disable:next function_parameter_count
    static func relocate<Prepared>(
        _ source: WorkspaceFileSystemLocation,
        to destination: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation,
        preparingCommit: (WorkspaceItemRelocation) throws -> Prepared,
        hooks: WorkspaceItemMutationHooks
    ) -> WorkspaceItemMutationOutcome<Prepared> {
        guard source.rootAuthority == destination.rootAuthority else { return .notMoved(.differentRootAuthority) }
        return performRelocationOrUnchanged(
            WorkspaceItemRelocation(source: source, destination: destination, expectation: expectation),
            sourceParentExpectation: sourceParentExpectation,
            destinationParentExpectation: destinationParentExpectation,
            preparingCommit: preparingCommit,
            hooks: hooks
        )
    }

    public static func restoreIndeterminateRelocation(
        from retainedSource: WorkspaceFileSystemLocation,
        to workspaceDestination: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation
    ) -> WorkspaceItemMutationOutcome<Void> {
        restoreIndeterminateRelocation(
            from: retainedSource, to: workspaceDestination, expecting: expectation,
            sourceParentExpectation: sourceParentExpectation,
            destinationParentExpectation: destinationParentExpectation, hooks: .production
        )
    }

    // swiftlint:disable:next function_parameter_count
    static func restoreIndeterminateRelocation(
        from retainedSource: WorkspaceFileSystemLocation,
        to workspaceDestination: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation,
        hooks: WorkspaceItemMutationHooks
    ) -> WorkspaceItemMutationOutcome<Void> {
        guard !retainedSource.relativePath.containsPathSeparator,
              retainedSource.rootAuthority.directoryMutationExpectation == sourceParentExpectation
        else { return .notMoved(.sourceChanged) }
        return performRelocationOrUnchanged(
            WorkspaceItemRelocation(
                source: retainedSource,
                destination: workspaceDestination,
                expectation: expectation
            ),
            sourceParentExpectation: sourceParentExpectation,
            destinationParentExpectation: destinationParentExpectation,
            preparingCommit: { _ in () },
            hooks: hooks
        )
    }
}
