import Darwin
import Foundation
import WorkspaceCore

extension WorkspaceAnchoredItemMutator {
    private struct Context {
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
            return validateSameLocationRelocation(
                relocation,
                sourceParentExpectation: sourceParentExpectation,
                destinationParentExpectation: destinationParentExpectation,
                preparingCommit: preparingCommit
            )
        }

        return WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: relocation.source) {
            WorkspaceAnchoredFileSystem.withSecurityScopedAccess(to: relocation.destination) {
                do {
                    return try WorkspaceAnchoredFileSystem.withAnchoredParent(
                        at: relocation.source, hooks: .production
                    ) { sc, sp, sl in
                        try WorkspaceAnchoredFileSystem.withAnchoredParent(
                            at: relocation.destination, hooks: .production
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

    private static func validateSameLocationRelocation<Prepared>(
        _ relocation: WorkspaceItemRelocation,
        sourceParentExpectation: WorkspaceItemMutationExpectation,
        destinationParentExpectation: WorkspaceItemMutationExpectation,
        preparingCommit: (WorkspaceItemRelocation) throws -> Prepared
    ) -> WorkspaceItemMutationOutcome<Prepared> {
        do {
            guard try WorkspaceNoFollowItemInspector.inspect(at: relocation.source) == relocation.expectation else {
                return .notMoved(.sourceChanged)
            }
            guard try WorkspaceNoFollowItemInspector.inspectParent(of: relocation.source) == sourceParentExpectation
            else { return .notMoved(.sourceChanged) }
            guard try WorkspaceNoFollowItemInspector.inspectParent(of: relocation.destination)
                == destinationParentExpectation
            else { return .notMoved(.destinationChanged) }
        } catch {
            return .notMoved(failure(for: error, missingIsSource: true))
        }
        do {
            return try .movedAndDurable(relocation: relocation, preparedCommit: preparingCommit(relocation))
        } catch {
            return .notMoved(.commitPreparationFailed)
        }
    }

    private static func execute<Prepared>(
        _ ctx: Context,
        preparingCommit: (WorkspaceItemRelocation) throws -> Prepared
    ) -> WorkspaceItemMutationOutcome<Prepared> {
        let expectation = ctx.relocation.expectation
        do {
            try preflightAndRename(ctx, expectation: expectation)
        } catch {
            return .notMoved(failure(for: error, missingIsSource: true))
        }

        let movedEntry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
        do {
            movedEntry = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                parentDescriptor: ctx.dstParent, component: ctx.dstLeaf
            )
            ctx.hooks.emit(.didRename)
        } catch {
            return .movedButIndeterminate(.init(
                relocation: ctx.relocation, reason: failure(for: error), preparedCommit: nil
            ))
        }

        do {
            try validatePostflight(ctx, expectation: expectation, movedEntry: movedEntry)
        } catch {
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

        return syncAndFinalizeRelocation(
            ctx, expectation: expectation, movedEntry: movedEntry, preparedCommit: preparedCommit
        )
    }

    private static func preflightAndRename(
        _ ctx: Context,
        expectation: WorkspaceItemMutationExpectation
    ) throws {
        guard let srcEntry = try WorkspaceAnchoredFileSystem.exactDirectoryEntry(
            parentDescriptor: ctx.srcParent, leaf: ctx.srcLeaf
        ) else {
            throw WorkspaceItemMutationFailure.sourceMissing
        }
        guard srcEntry.mutationExpectation == expectation else { throw WorkspaceItemMutationFailure.sourceChanged }
        try requireAvailableDestination(ctx, sourceEntry: srcEntry)
        try validateParentsAndChains(ctx)
        try WorkspaceAnchoredFileSystem.validateNameStillReferencesEntry(
            parentDescriptor: ctx.srcParent, leaf: ctx.srcLeaf, entry: srcEntry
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
    }

    private static func syncAndFinalizeRelocation<Prepared>(
        _ ctx: Context,
        expectation: WorkspaceItemMutationExpectation,
        movedEntry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity,
        preparedCommit: Prepared
    ) -> WorkspaceItemMutationOutcome<Prepared> {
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
            return .movedAndDurable(relocation: ctx.relocation, preparedCommit: preparedCommit)
        } catch {
            return .movedButIndeterminate(.init(
                relocation: ctx.relocation, reason: failure(for: error),
                preparedCommit: preparedCommit, actualMovedExpectation: movedEntry.mutationExpectation
            ))
        }
    }

    private static func requireAvailableDestination(
        _ ctx: Context,
        sourceEntry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
    ) throws {
        if try WorkspaceAnchoredFileSystem.exactDirectoryEntry(
            parentDescriptor: ctx.dstParent, leaf: ctx.dstLeaf
        ) != nil {
            throw WorkspaceItemMutationFailure.destinationExists
        }
        let resolved: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
        do {
            resolved = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                parentDescriptor: ctx.dstParent, component: ctx.dstLeaf
            )
        } catch WorkspaceAnchoredFileSystemError.missing { return }
        let srcID = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(ctx.srcParent)
        let dstID = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(ctx.dstParent)
        guard srcID == dstID, resolved == sourceEntry, !ctx.srcLeaf.utf8.elementsEqual(ctx.dstLeaf.utf8) else {
            throw WorkspaceItemMutationFailure.destinationExists
        }
    }

    private static func validateParentsAndChains(_ ctx: Context) throws {
        try ctx.srcChain.validateNamespace()
        try ctx.dstChain.validateNamespace()
        guard ctx.srcParentExp.kind == .directory,
              try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(ctx.srcParent) == ctx.srcParentExp.identity
        else { throw WorkspaceItemMutationFailure.sourceChanged }
        guard ctx.dstParentExp.kind == .directory,
              try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(ctx.dstParent) == ctx.dstParentExp.identity
        else { throw WorkspaceItemMutationFailure.destinationChanged }
    }

    private static func validatePostflight(
        _ ctx: Context,
        expectation: WorkspaceItemMutationExpectation,
        movedEntry: WorkspaceAnchoredFileSystem.DirectoryEntryIdentity
    ) throws {
        guard let dstEntry = try WorkspaceAnchoredFileSystem.exactDirectoryEntry(
                  parentDescriptor: ctx.dstParent, leaf: ctx.dstLeaf
              ),
              dstEntry == movedEntry
        else { throw WorkspaceItemMutationFailure.namespaceChanged }
        guard dstEntry.mutationExpectation == expectation else { throw WorkspaceItemMutationFailure.sourceChanged }
        if try WorkspaceAnchoredFileSystem.exactDirectoryEntry(
            parentDescriptor: ctx.srcParent, leaf: ctx.srcLeaf
        ) != nil {
            throw WorkspaceItemMutationFailure.namespaceChanged
        }
        try validateParentsAndChains(ctx)
        try WorkspaceAnchoredFileSystem.validateNameStillReferencesEntry(
            parentDescriptor: ctx.dstParent, leaf: ctx.dstLeaf, entry: dstEntry
        )
    }

    private static func renameExclusive(_ ctx: Context) -> Int32 {
        ctx.relocation.destination.rootAuthority.withRetainedRootDescriptor { dstRoot in
            ctx.srcLeaf.withCStringPreservingErrno { srcLeaf in
                ctx.relocation.destination.relativePath.withCStringPreservingErrno { dstPath in
                    Darwin.renameatx_np(
                        ctx.srcParent, srcLeaf, dstRoot, dstPath, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)
                    )
                }
            }
        }
    }

    private static func failure(for error: Error, missingIsSource: Bool = false) -> WorkspaceItemMutationFailure {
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
