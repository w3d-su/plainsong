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

    public static func inspectExact(at location: WorkspaceFileSystemLocation) throws
        -> WorkspaceItemMutationExpectation
    {
        try inspectEntry(at: location, exact: true)
    }

    public static func inspectParent(of location: WorkspaceFileSystemLocation) throws
        -> WorkspaceItemMutationExpectation
    {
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

private extension WorkspaceAnchoredItemMutator {
    struct Context {
        let relocation: WorkspaceItemRelocation
        let srcChain: WorkspaceAnchoredFileSystem.DirectoryDescriptorChain
        let srcParent: Int32
        let srcLeaf: String
        let dstChain: WorkspaceAnchoredFileSystem.DirectoryDescriptorChain
        let dstParent: Int32
        let dstLeaf: String
        let srcParentExp: WorkspaceItemMutationExpectation
        let dstParentExp: WorkspaceItemMutationExpectation
        let hooks: WorkspaceItemMutationHooks
    }

    static func performRelocationOrUnchanged<Prepared>(
        _ relocation: WorkspaceItemRelocation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation,
        preparingCommit: (WorkspaceItemRelocation) throws -> Prepared,
        hooks: WorkspaceItemMutationHooks
    ) -> WorkspaceItemMutationOutcome<Prepared> {
        if relocation.expectation.kind == .directory,
           relocation.source.rootAuthority == relocation.destination.rootAuthority,
           relocation.destination.relativePath.isByteExactDescendant(of: relocation.source.relativePath)
        { return .notMoved(.destinationInsideSource) }

        if relocation.source == relocation.destination {
            do {
                guard try WorkspaceNoFollowItemInspector.inspect(at: relocation.source) == relocation.expectation else {
                    return .notMoved(.sourceChanged)
                }
                guard try WorkspaceNoFollowItemInspector
                    .inspectParent(of: relocation.source) == sourceParentExpectation
                else {
                    return .notMoved(.sourceChanged)
                }
                guard try WorkspaceNoFollowItemInspector
                    .inspectParent(of: relocation.destination) == destinationParentExpectation
                else {
                    return .notMoved(.destinationChanged)
                }
            } catch {
                return .notMoved(failure(for: error, missingIsSource: true))
            }
            do { return try .movedAndDurable(relocation: relocation, preparedCommit: preparingCommit(relocation))
            } catch {
                return .notMoved(.commitPreparationFailed)
            }
        }

        return WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: relocation.source) {
            WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: relocation.destination) {
                do {
                    return try WorkspaceAnchoredFileSystem.withAnchoredParent(
                        at: relocation.source,
                        hooks: .production
                    ) { sc, sp, sl in
                        try WorkspaceAnchoredFileSystem.withAnchoredParent(
                            at: relocation.destination,
                            hooks: .production
                        ) { dc, dp, dl in
                            execute(
                                Context(
                                    relocation: relocation, srcChain: sc, srcParent: sp, srcLeaf: sl,
                                    dstChain: dc, dstParent: dp, dstLeaf: dl,
                                    srcParentExp: sourceParentExpectation, dstParentExp: destinationParentExpectation,
                                    hooks: hooks
                                ),
                                preparingCommit: preparingCommit
                            )
                        }
                    }
                } catch {
                    return .notMoved(failure(for: error, missingIsSource: true))
                }
            }
        }
    }

    static func execute<Prepared>(_ ctx: Context,
                                  preparingCommit: (WorkspaceItemRelocation) throws -> Prepared)
        -> WorkspaceItemMutationOutcome<
            Prepared
        >
    {
        let expectation = ctx.relocation.expectation
        do {
            guard let srcEntry = try WorkspaceAnchoredFileSystem.exactDirectoryEntry(
                parentDescriptor: ctx.srcParent,
                leaf: ctx.srcLeaf
            ) else {
                throw WorkspaceItemMutationFailure.sourceMissing
            }
            guard srcEntry.mutationExpectation == expectation else { throw WorkspaceItemMutationFailure.sourceChanged }
            try requireAvailableDestination(ctx, sourceEntry: srcEntry)
            try validateParentsAndChains(ctx)
            try WorkspaceAnchoredFileSystem.validateNameStillReferencesEntry(
                parentDescriptor: ctx.srcParent,
                leaf: ctx.srcLeaf,
                entry: srcEntry
            )
            try ctx.hooks.check(.willRename)
            guard renameExclusive(ctx) == 0 else {
                throw switch errno {
                case EEXIST, ENOTEMPTY: WorkspaceItemMutationFailure.destinationExists
                case ENOENT, ENOTDIR: WorkspaceItemMutationFailure.sourceChanged
                case EXDEV: WorkspaceItemMutationFailure.crossDevice
                default: WorkspaceItemMutationFailure.unreadable
                }
            }
        } catch {
            return .notMoved(failure(for: error, missingIsSource: true))
        }

        let movedEntry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
        do {
            movedEntry = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                parentDescriptor: ctx.dstParent,
                component: ctx.dstLeaf
            )
            ctx.hooks.emit(.didRename)
        } catch {
            return .movedButIndeterminate(.init(
                relocation: ctx.relocation,
                reason: failure(for: error),
                preparedCommit: nil
            ))
        }

        do { try validatePostflight(ctx, expectation: expectation, movedEntry: movedEntry) } catch {
            return .movedButIndeterminate(.init(
                relocation: ctx.relocation, reason: failure(for: error), preparedCommit: nil,
                actualMovedExpectation: movedEntry.mutationExpectation
            ))
        }

        let preparedCommit: Prepared
        do {
            try ctx.hooks.check(.willPrepareCommit)
            preparedCommit = try preparingCommit(ctx.relocation)
        } catch {
            return .movedButIndeterminate(.init(
                relocation: ctx.relocation, reason: .commitPreparationFailed, preparedCommit: nil,
                actualMovedExpectation: movedEntry.mutationExpectation
            ))
        }

        do {
            try ctx.hooks.check(.willSyncDestinationParent)
            try WorkspaceAnchoredFileSystem.syncDirectory(ctx.dstParent)
            if try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(ctx.srcParent)
                != WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(ctx.dstParent)
            {
                try ctx.hooks.check(.willSyncSourceParent)
                try WorkspaceAnchoredFileSystem.syncDirectory(ctx.srcParent)
            }
            try validatePostflight(ctx, expectation: expectation, movedEntry: movedEntry)
        } catch {
            return .movedButIndeterminate(.init(
                relocation: ctx.relocation, reason: failure(for: error),
                preparedCommit: preparedCommit, actualMovedExpectation: movedEntry.mutationExpectation
            ))
        }
        return .movedAndDurable(relocation: ctx.relocation, preparedCommit: preparedCommit)
    }

    static func requireAvailableDestination(
        _ ctx: Context,
        sourceEntry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
    ) throws {
        if try WorkspaceAnchoredFileSystem
            .exactDirectoryEntry(parentDescriptor: ctx.dstParent, leaf: ctx.dstLeaf) != nil
        {
            throw WorkspaceItemMutationFailure.destinationExists
        }
        let resolved: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
        do {
            resolved = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                parentDescriptor: ctx.dstParent,
                component: ctx.dstLeaf
            )
        } catch WorkspaceAnchoredFileSystemError.missing { return }
        let srcID = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(ctx.srcParent)
        let dstID = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(ctx.dstParent)
        guard srcID == dstID, resolved == sourceEntry, !ctx.srcLeaf.utf8.elementsEqual(ctx.dstLeaf.utf8) else {
            throw WorkspaceItemMutationFailure.destinationExists
        }
    }

    static func validateParentsAndChains(_ ctx: Context) throws {
        try ctx.srcChain.validateNamespace()
        try ctx.dstChain.validateNamespace()
        guard ctx.srcParentExp.kind == .directory,
              try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(ctx.srcParent) == ctx.srcParentExp.identity
        else { throw WorkspaceItemMutationFailure.sourceChanged }
        guard ctx.dstParentExp.kind == .directory,
              try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(ctx.dstParent) == ctx.dstParentExp.identity
        else { throw WorkspaceItemMutationFailure.destinationChanged }
    }

    static func validatePostflight(
        _ ctx: Context,
        expectation: WorkspaceItemMutationExpectation,
        movedEntry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
    ) throws {
        guard let dstEntry = try WorkspaceAnchoredFileSystem.exactDirectoryEntry(
                  parentDescriptor: ctx.dstParent,
                  leaf: ctx.dstLeaf
              ),
              dstEntry == movedEntry
        else { throw WorkspaceItemMutationFailure.namespaceChanged }
        guard dstEntry.mutationExpectation == expectation else { throw WorkspaceItemMutationFailure.sourceChanged }
        if try WorkspaceAnchoredFileSystem
            .exactDirectoryEntry(parentDescriptor: ctx.srcParent, leaf: ctx.srcLeaf) != nil
        {
            throw WorkspaceItemMutationFailure.namespaceChanged
        }
        try validateParentsAndChains(ctx)
        try WorkspaceAnchoredFileSystem.validateNameStillReferencesEntry(
            parentDescriptor: ctx.dstParent,
            leaf: ctx.dstLeaf,
            entry: dstEntry
        )
    }

    static func renameExclusive(_ ctx: Context) -> Int32 {
        ctx.relocation.destination.rootAuthority.withRetainedRootDescriptor { dstRoot in
            ctx.srcLeaf.withCStringPreservingErrno { srcLeaf in
                ctx.relocation.destination.relativePath.withCStringPreservingErrno { dstPath in
                    Darwin.renameatx_np(
                        ctx.srcParent,
                        srcLeaf,
                        dstRoot,
                        dstPath,
                        UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)
                    )
                }
            }
        }
    }

    static func failure(for error: Error, missingIsSource: Bool = false) -> WorkspaceItemMutationFailure {
        if let failure = error as? WorkspaceItemMutationFailure { return failure }
        guard let anchored = error as? WorkspaceAnchoredFileSystemError else { return .unreadable }
        return switch anchored {
        case .missing: missingIsSource ? .sourceMissing : .namespaceChanged
        case .changedIdentity: .sourceChanged
        case .namespaceChanged, .symbolicLink, .notRegularFile, .unstable: .namespaceChanged
        case .durabilityFailed: .durabilityFailed
        case .cancelled: .cancelled
        default: .unreadable
        }
    }
}

extension WorkspaceAnchoredFileSystem.DirectoryEntryIdentity {
    var mutationExpectation: WorkspaceItemMutationExpectation {
        WorkspaceItemMutationExpectation(identity: identity, kind: WorkspaceFileSystemItemKind(mode: fileType))
    }
}

private extension String {
    func isByteExactDescendant(of ancestor: String) -> Bool {
        let ancestorComps = ancestor.splitOnPathSeparator(omittingEmptySubsequences: true)
        let comps = splitOnPathSeparator(omittingEmptySubsequences: true)
        guard comps.count > ancestorComps.count else { return false }
        return zip(comps, ancestorComps).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }
}
