import Darwin
import Foundation
import WorkspaceCore

/// Captures one exact no-follow identity from a retained root-relative location.
public enum WorkspaceNoFollowItemInspector {
    public static func inspect(at location: WorkspaceFileSystemLocation) throws -> WorkspaceItemMutationExpectation {
        try inspectEntry(at: location, exact: false)
    }

    /// Captures only the directory entry whose literal UTF-8 spelling matches the retained
    /// location. Unlike a normal path lookup, this does not accept a case- or
    /// normalization-equivalent sibling on a case-insensitive filesystem.
    public static func inspectExact(
        at location: WorkspaceFileSystemLocation
    ) throws -> WorkspaceItemMutationExpectation {
        try inspectEntry(at: location, exact: true)
    }

    public static func inspectParent(
        of location: WorkspaceFileSystemLocation
    ) throws -> WorkspaceItemMutationExpectation {
        try WorkspaceAnchoredFileSystem.withScopedParent(at: location) { chain, parent, _ in
            let id = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(parent)
            try chain.validateNamespace()
            return WorkspaceItemMutationExpectation(identity: id, kind: .directory)
        }
    }

    /// Throws when the parent folder cannot take a new item of `kind`: `.writeNotPermitted` for a
    /// read-only or locked folder, and the volume's own reason when it is read-only or does not
    /// advertise an exclusive rename.
    public static func requireParentAccepts(
        _ kind: WorkspaceFileSystemItemKind, at location: WorkspaceFileSystemLocation
    ) throws {
        try requireParentAccepts(kind, at: location, hooks: .production)
    }

    static func requireParentAccepts(
        _ kind: WorkspaceFileSystemItemKind, at location: WorkspaceFileSystemLocation,
        hooks: WorkspaceAnchoredFileSystem.Hooks
    ) throws {
        try WorkspaceAnchoredFileSystem.withScopedParent(at: location, hooks: hooks) { chain, parent, _ in
            if let refusal = WorkspaceAnchoredFileSystem.volumeRefusal(for: .missing, parent: parent, hooks: hooks) {
                throw refusal
            }
            // An access list can allow files and deny folders, or the reverse. `W_OK` asks for both.
            let addsItem = kind == .directory ? _APPEND_OK : _WRITE_OK
            let accepts = Darwin.faccessat(parent, ".", addsItem | _EXECUTE_OK, 0) == 0
            try chain.validateNamespace()
            guard accepts else { throw WorkspaceAnchoredFileSystemError.writeNotPermitted }
        }
    }

    /// Returns the filesystem's name-comparison policy for the exact retained parent.
    public static func parentIsCaseSensitive(of location: WorkspaceFileSystemLocation) throws -> Bool {
        try WorkspaceAnchoredFileSystem.withScopedParent(at: location) { chain, parent, _ in
            let cs = try WorkspaceAnchoredFileSystem.directoryIsCaseSensitive(parent)
            try chain.validateNamespace()
            return cs
        }
    }

    /// Returns the retained root directory's name-comparison policy. This is a fail-closed
    /// fallback for ownership reservations whose immediate parent no longer exists; the root
    /// descriptor remains authoritative even when no descendant path can be opened.
    public static func rootIsCaseSensitive(of location: WorkspaceFileSystemLocation) throws -> Bool {
        try WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: location) {
            try location.rootAuthority.withRetainedRootDescriptor(WorkspaceAnchoredFileSystem.directoryIsCaseSensitive)
        }
    }

    private static func inspectEntry(
        at location: WorkspaceFileSystemLocation, exact: Bool
    ) throws -> WorkspaceItemMutationExpectation {
        try WorkspaceAnchoredFileSystem.withScopedParent(at: location) { chain, parent, leaf in
            let entry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
            if exact {
                guard let matched = try WorkspaceAnchoredFileSystem.exactDirectoryEntry(
                    parentDescriptor: parent,
                    leaf: leaf
                )
                else { throw WorkspaceAnchoredFileSystemError.missing }
                entry = matched
            } else {
                entry = try WorkspaceAnchoredFileSystem.entryIdentity(parent, leaf)
            }
            try chain.validateNamespace()
            try WorkspaceAnchoredFileSystem.validateEntry(parent, leaf, entry)
            return entry.mutationExpectation
        }
    }
}

enum WorkspaceItemMutationEvent: Equatable {
    case willRename, didRename, willPrepareCommit, willSyncDestinationParent, willSyncSourceParent
}

struct WorkspaceItemMutationHooks {
    static let production = WorkspaceItemMutationHooks()
    var eventHandler: (@Sendable (WorkspaceItemMutationEvent) -> Void)?
    var injectedFailure: (@Sendable (WorkspaceItemMutationEvent) -> WorkspaceItemMutationFailure?)?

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
        _ source: WorkspaceFileSystemLocation, to destination: WorkspaceFileSystemLocation,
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
        _ source: WorkspaceFileSystemLocation, to destination: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation,
        preparingCommit: (WorkspaceItemRelocation) throws -> Prepared,
        hooks: WorkspaceItemMutationHooks
    ) -> WorkspaceItemMutationOutcome<Prepared> {
        guard source.rootAuthority == destination.rootAuthority else { return .notMoved(.differentRootAuthority) }
        return performRelocation(
            .init(source: source, destination: destination, expectation: expectation),
            sourceParentExpectation, destinationParentExpectation, preparingCommit, hooks
        )
    }

    /// Restores an indeterminate relocation from an exact parent authority that was retained
    /// or freshly resolved by recovery. Unlike a forward relocation, this recovery-only path
    /// may cross root authorities, but it still requires the original item and both parents to
    /// match their captured identities and never replaces an occupied destination.
    public static func restoreIndeterminateRelocation(
        from retainedSource: WorkspaceFileSystemLocation, to workspaceDestination: WorkspaceFileSystemLocation,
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
        from retainedSource: WorkspaceFileSystemLocation, to workspaceDestination: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceItemMutationExpectation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation,
        hooks: WorkspaceItemMutationHooks
    ) -> WorkspaceItemMutationOutcome<Void> {
        guard !retainedSource.relativePath.containsPathSeparator,
              retainedSource.rootAuthority.directoryMutationExpectation == sourceParentExpectation
        else { return .notMoved(.sourceChanged) }
        return performRelocation(
            .init(source: retainedSource, destination: workspaceDestination, expectation: expectation),
            sourceParentExpectation, destinationParentExpectation, { _ in () }, hooks
        )
    }
}

private struct ParentAnchor {
    let chain: WorkspaceAnchoredFileSystem.DirectoryDescriptorChain
    let parent: Int32
    let leaf: String
    let expectation: WorkspaceItemMutationExpectation
}

private struct RelocationRunner {
    let relocation: WorkspaceItemRelocation
    let src: ParentAnchor
    let dst: ParentAnchor
    let hooks: WorkspaceItemMutationHooks

    func run<Prepared>(_ preparingCommit: (WorkspaceItemRelocation) throws -> Prepared)
        -> WorkspaceItemMutationOutcome<Prepared>
    {
        do { try preflightAndRename() } catch { return .notMoved(.from(error, missingAs: .sourceMissing)) }
        let moved: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
        do {
            moved = try WorkspaceAnchoredFileSystem.entryIdentity(dst.parent, dst.leaf)
            hooks.emit(.didRename)
        } catch {
            return .movedButIndeterminate(.init(relocation: relocation, reason: .from(error), preparedCommit: nil))
        }
        let actual = moved.mutationExpectation
        do { try validatePostflight(moved) } catch {
            return .movedButIndeterminate(.init(
                relocation: relocation,
                reason: .from(error),
                preparedCommit: nil,
                actualMovedExpectation: actual
            ))
        }
        let commit: Prepared
        do {
            try hooks.check(.willPrepareCommit)
            commit = try preparingCommit(relocation)
        } catch {
            return .movedButIndeterminate(.init(
                relocation: relocation,
                reason: .commitPreparationFailed,
                preparedCommit: nil,
                actualMovedExpectation: actual
            ))
        }
        do {
            try hooks.check(.willSyncDestinationParent)
            try WorkspaceAnchoredFileSystem.syncDirectory(dst.parent)
            if try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(src.parent)
                != WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(dst.parent)
            {
                try hooks.check(.willSyncSourceParent)
                try WorkspaceAnchoredFileSystem.syncDirectory(src.parent)
            }
            try validatePostflight(moved)
            return .movedAndDurable(relocation: relocation, preparedCommit: commit)
        } catch {
            return .movedButIndeterminate(.init(
                relocation: relocation,
                reason: .from(error),
                preparedCommit: commit,
                actualMovedExpectation: actual
            ))
        }
    }

    private func preflightAndRename() throws {
        guard let srcEntry = try WorkspaceAnchoredFileSystem.exactDirectoryEntry(
            parentDescriptor: src.parent,
            leaf: src.leaf
        )
        else { throw WorkspaceItemMutationFailure.sourceMissing }
        guard srcEntry.mutationExpectation == relocation.expectation
        else { throw WorkspaceItemMutationFailure.sourceChanged }
        if try WorkspaceAnchoredFileSystem.exactDirectoryEntry(parentDescriptor: dst.parent, leaf: dst.leaf) != nil {
            throw WorkspaceItemMutationFailure.destinationExists
        }
        if let resolved = try? WorkspaceAnchoredFileSystem.entryIdentity(dst.parent, dst.leaf) {
            let sameParent = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(src.parent)
                == WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(dst.parent)
            guard sameParent, resolved == srcEntry, !src.leaf.utf8.elementsEqual(dst.leaf.utf8) else {
                throw WorkspaceItemMutationFailure.destinationExists
            }
        }
        try validateParents()
        try WorkspaceAnchoredFileSystem.validateEntry(src.parent, src.leaf, srcEntry)
        try hooks.check(.willRename)
        let renamed = relocation.destination.rootAuthority.withRetainedRootDescriptor { dstRoot in
            DarwinFS.renameNoFollow(
                from: src.parent, src.leaf, to: dstRoot, relocation.destination.relativePath, flags: UInt32(RENAME_EXCL)
            )
        }
        guard renamed == 0 else {
            throw switch errno {
            case EEXIST, ENOTEMPTY: WorkspaceItemMutationFailure.destinationExists
            case ENOENT, ENOTDIR: WorkspaceItemMutationFailure.sourceChanged
            case EXDEV: WorkspaceItemMutationFailure.crossDevice
            default: WorkspaceItemMutationFailure.unreadable
            }
        }
    }

    private func validateParents() throws {
        try src.chain.validateNamespace()
        try dst.chain.validateNamespace()
        guard src.expectation.kind == .directory,
              try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(src.parent) == src.expectation.identity
        else { throw WorkspaceItemMutationFailure.sourceChanged }
        guard dst.expectation.kind == .directory,
              try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(dst.parent) == dst.expectation.identity
        else { throw WorkspaceItemMutationFailure.destinationChanged }
    }

    private func validatePostflight(_ moved: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity) throws {
        guard let dstEntry = try WorkspaceAnchoredFileSystem.exactDirectoryEntry(
                  parentDescriptor: dst.parent,
                  leaf: dst.leaf
              ),
              dstEntry == moved
        else { throw WorkspaceItemMutationFailure.namespaceChanged }
        guard dstEntry.mutationExpectation == relocation.expectation
        else { throw WorkspaceItemMutationFailure.sourceChanged }
        if try WorkspaceAnchoredFileSystem.exactDirectoryEntry(parentDescriptor: src.parent, leaf: src.leaf) != nil {
            throw WorkspaceItemMutationFailure.namespaceChanged
        }
        try validateParents()
        try WorkspaceAnchoredFileSystem.validateEntry(dst.parent, dst.leaf, dstEntry)
    }
}

private extension WorkspaceAnchoredItemMutator {
    static func performRelocation<Prepared>(
        _ relocation: WorkspaceItemRelocation,
        _ srcParentExp: WorkspaceItemMutationExpectation, _ dstParentExp: WorkspaceItemMutationExpectation,
        _ preparingCommit: (WorkspaceItemRelocation) throws -> Prepared, _ hooks: WorkspaceItemMutationHooks
    ) -> WorkspaceItemMutationOutcome<Prepared> {
        if relocation.expectation.kind == .directory,
           relocation.source.rootAuthority == relocation.destination.rootAuthority,
           relocation.destination.relativePath.isByteExactDescendant(of: relocation.source.relativePath)
        { return .notMoved(.destinationInsideSource) }

        if relocation.source == relocation.destination {
            do {
                guard try WorkspaceNoFollowItemInspector.inspect(at: relocation.source) == relocation.expectation,
                      try WorkspaceNoFollowItemInspector.inspectParent(of: relocation.source) == srcParentExp
                else { return .notMoved(.sourceChanged) }
                guard try WorkspaceNoFollowItemInspector.inspectParent(of: relocation.destination) == dstParentExp
                else {
                    return .notMoved(.destinationChanged)
                }
            } catch { return .notMoved(.from(error, missingAs: .sourceMissing)) }
            do {
                return try .movedAndDurable(relocation: relocation, preparedCommit: preparingCommit(relocation))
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
                            let src = ParentAnchor(chain: sc, parent: sp, leaf: sl, expectation: srcParentExp)
                            let dst = ParentAnchor(chain: dc, parent: dp, leaf: dl, expectation: dstParentExp)
                            return RelocationRunner(relocation: relocation, src: src, dst: dst, hooks: hooks)
                                .run(preparingCommit)
                        }
                    }
                } catch { return .notMoved(.from(error, missingAs: .sourceMissing)) }
            }
        }
    }
}

private extension String {
    func isByteExactDescendant(of ancestor: String) -> Bool {
        let ac = ancestor.splitOnPathSeparator(omittingEmptySubsequences: true)
        let pc = splitOnPathSeparator(omittingEmptySubsequences: true)
        return pc.count > ac.count && zip(pc, ac).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }
}
