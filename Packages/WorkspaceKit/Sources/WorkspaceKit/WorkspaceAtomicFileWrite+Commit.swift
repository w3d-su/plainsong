import Darwin
import Foundation

extension WorkspaceAnchoredFileSystem {
    static func commitExistingWrite(_ context: ExistingWriteContext) -> WorkspaceFileWriteOutcome {
        let commit = context.commit
        do {
            try performSwapForExistingWrite(context)
        } catch {
            let target = ArtifactRemovalTarget(
                name: commit.prepared.name, location: commit.prepared.location,
                expectedIdentity: commit.prepared.metadata.identity, borrowedDescriptor: commit.prepared.descriptor
            )
            let state = removeArtifact(target, context: commit.artifactRemovalContext, unlinkCall: .cleanupTemporary)
            return postCleanupOutcome(
                reason: normalizedError(error), artifactState: state,
                prepared: PreparedRecoveryMaterial(commit.prepared),
                context: PostCleanupDestinationContext(existing: context)
            )
        }

        commit.hooks.emit(.didCommit(.swap))
        let afterSwapFailure = injectedError(from: commit.hooks, at: .afterRenameSwap)
        let displaced: DirectoryEntryIdentity
        switch captureDisplacedEntry(context, afterSwapFailure: afterSwapFailure) {
        case let .captured(entry): displaced = entry
        case let .failed(outcome): return outcome
        }
        if let afterSwapFailure {
            return rollbackExistingWrite(reason: afterSwapFailure, displacedEntry: displaced, context: context)
        }
        return finalizeExistingWrite(context, displaced: displaced)
    }

    private static func performSwapForExistingWrite(_ context: ExistingWriteContext) throws {
        let commit = context.commit
        if let expected = context.expectedContent {
            try validateExpectedContent(
                descriptor: context.originalDescriptor, metadata: context.originalMetadata,
                expectedContent: expected, forceRead: commit.hooks.hasTestInstrumentation
            )
        }
        try commit.validateNamespaces()
        try validateNameStillReferencesDescriptor(
            parentDescriptor: commit.parentDescriptor, leaf: commit.leaf, metadata: context.originalMetadata
        )
        try checkCancellation()
        commit.hooks.emit(.willCommit(.swap))
        try commit.hooks.check(.renameSwap)
        try commit.validateNamespaces()
        try validatePreparedWrite(commit.prepared, parentDescriptor: commit.staging.descriptor, hooks: commit.hooks)
        try validateNameStillReferencesDescriptor(
            parentDescriptor: commit.parentDescriptor, leaf: commit.leaf, metadata: context.originalMetadata
        )
        guard commit.swapStagedNameWithLeaf() == 0 else {
            throw writeFailure(errorNumber: errno, otherwise: .unreadable)
        }
    }

    private enum DisplacedEntryCapture {
        case captured(DirectoryEntryIdentity)
        case failed(WorkspaceFileWriteOutcome)
    }

    private static func captureDisplacedEntry(
        _ context: ExistingWriteContext,
        afterSwapFailure: WorkspaceAnchoredFileSystemError?
    ) -> DisplacedEntryCapture {
        let commit = context.commit
        let displaced: DirectoryEntryIdentity
        do {
            try commit.hooks.check(.captureDisplacedEntry)
            displaced = try directoryEntryIdentity(
                parentDescriptor: commit.staging.descriptor, component: commit.prepared.name
            )
            try validateNameStillReferencesEntry(
                parentDescriptor: commit.staging.descriptor, leaf: commit.prepared.name, entry: displaced
            )
            commit.hooks.emit(.displacedEntryCaptured)
        } catch {
            return .failed(indeterminate(
                reason: afterSwapFailure ?? normalizedError(error),
                preparedMetadata: commit.prepared.metadata,
                artifactState: artifactState(
                    named: commit.prepared.name, location: commit.prepared.location,
                    expectedIdentity: context.originalMetadata.identity, context: commit.artifactRemovalContext
                )
            ))
        }
        guard displaced.isRegularFile, displaced.identity == context.originalMetadata.identity else {
            let unexpected: WorkspaceAnchoredFileSystemError = switch displaced.fileType {
            case S_IFLNK: .symbolicLink
            case S_IFREG: .changedIdentity
            default: .notRegularFile
            }
            return .failed(indeterminate(
                reason: afterSwapFailure ?? unexpected,
                preparedMetadata: commit.prepared.metadata,
                artifactState: .removalIndeterminate(commit.prepared.location)
            ))
        }
        return .captured(displaced)
    }

    private static func finalizeExistingWrite(
        _ context: ExistingWriteContext,
        displaced: DirectoryEntryIdentity
    ) -> WorkspaceFileWriteOutcome {
        let commit = context.commit
        do {
            try commit.hooks.check(.validateCommittedLeaf)
            try validateCommittedExisting(context, displacedEntry: displaced)
            try commit.hooks.check(.syncCommittedDirectory)
            try syncDirectory(commit.parentDescriptor)
            try validateCommittedExisting(context, displacedEntry: displaced)
        } catch {
            return rollbackExistingWrite(reason: normalizedError(error), displacedEntry: displaced, context: context)
        }

        let target = ArtifactRemovalTarget(
            name: commit.prepared.name, location: commit.prepared.location,
            expectedIdentity: displaced.identity, borrowedDescriptor: context.originalDescriptor
        )
        let cleanup = removeArtifactResult(
            target, context: commit.artifactRemovalContext,
            unlinkCall: .unlinkRollbackArtifact, syncCall: .syncCleanupDirectory
        )
        do {
            try validateCommittedLeaf(commit)
            commit.hooks.emit(.postflight)
            let finalMetadata = try regularFileMetadata(descriptor: commit.prepared.descriptor)
            try validateNameStillReferencesDescriptor(
                parentDescriptor: commit.parentDescriptor, leaf: commit.leaf, metadata: finalMetadata
            )
            try validatePreparedContent(commit.prepared, hooks: commit.hooks)
            try commit.chain.validateNamespace()
            return durable(
                metadata: finalMetadata, cleanupState: cleanup.state, sha256Digest: commit.prepared.expectedSHA256Digest
            )
        } catch {
            return indeterminate(
                reason: normalizedError(error), preparedMetadata: commit.prepared.metadata, artifactState: cleanup.state
            )
        }
    }

    static func commitMissingWrite(_ context: WriteCommitContext) -> WorkspaceFileWriteOutcome {
        do {
            try performExclusiveRename(context)
        } catch {
            let target = ArtifactRemovalTarget(
                name: context.prepared.name, location: context.prepared.location,
                expectedIdentity: context.prepared.metadata.identity, borrowedDescriptor: context.prepared.descriptor
            )
            let state = removeArtifact(target, context: context.artifactRemovalContext, unlinkCall: .cleanupTemporary)
            return postCleanupOutcome(
                reason: normalizedError(error), artifactState: state,
                prepared: PreparedRecoveryMaterial(context.prepared),
                context: PostCleanupDestinationContext(missing: context)
            )
        }

        context.hooks.emit(.didCommit(.exclusiveCreate))
        do {
            return try finalizeMissingWrite(context)
        } catch {
            return rollbackMissingWrite(reason: normalizedError(error), context: context)
        }
    }

    private static func performExclusiveRename(_ context: WriteCommitContext) throws {
        try validateMissingName(parentDescriptor: context.parentDescriptor, leaf: context.leaf)
        try context.validateNamespaces()
        try checkCancellation()
        context.hooks.emit(.willCommit(.exclusiveCreate))
        try context.hooks.check(.renameExclusive)
        try context.validateNamespaces()
        try validatePreparedWrite(
            context.prepared, parentDescriptor: context.staging.descriptor, hooks: context.hooks
        )
        try validateMissingName(parentDescriptor: context.parentDescriptor, leaf: context.leaf)
        guard secureRename(
            from: context.staging.descriptor, context.prepared.name,
            to: context.parentDescriptor, context.leaf, flags: UInt32(RENAME_EXCL)
        ) == 0 else {
            let code = errno
            throw code == EEXIST
                ? WorkspaceAnchoredFileSystemError.changedIdentity
                : writeFailure(errorNumber: code, otherwise: .unreadable)
        }
    }

    private static func finalizeMissingWrite(_ context: WriteCommitContext) throws -> WorkspaceFileWriteOutcome {
        try context.hooks.check(.afterRenameExclusive)
        try context.hooks.check(.validateCommittedLeaf)
        try validateCommittedLeaf(context)
        try context.hooks.check(.syncCommittedDirectory)
        try syncDirectory(context.parentDescriptor)
        try validateCommittedLeaf(context)
        context.hooks.emit(.postflight)
        let finalMetadata = try regularFileMetadata(descriptor: context.prepared.descriptor)
        try validateNameStillReferencesDescriptor(
            parentDescriptor: context.parentDescriptor, leaf: context.leaf, metadata: finalMetadata
        )
        try validatePreparedContent(context.prepared, hooks: context.hooks)
        try context.chain.validateNamespace()
        return durable(
            metadata: finalMetadata, cleanupState: .none, sha256Digest: context.prepared.expectedSHA256Digest
        )
    }

    static func validatePreparedWrite(_ prepared: PreparedWrite, parentDescriptor: Int32, hooks: Hooks) throws {
        try validateNameStillReferencesDescriptor(
            parentDescriptor: parentDescriptor, leaf: prepared.name, metadata: prepared.metadata
        )
        try validatePreparedContent(prepared, hooks: hooks)
    }

    static func validatePreparedContent(_ prepared: PreparedWrite, hooks: Hooks) throws {
        let before = try regularFileMetadata(descriptor: prepared.descriptor)
        guard before.identity == prepared.metadata.identity else {
            throw WorkspaceAnchoredFileSystemError.changedIdentity
        }
        guard before.byteCount == prepared.expectedByteCount else {
            throw WorkspaceAnchoredFileSystemError.changedContent
        }
        let mtimeChanged = before.modificationSeconds != prepared.metadata.modificationSeconds
            || before.modificationNanoseconds != prepared.metadata.modificationNanoseconds
        guard mtimeChanged || hooks.hasTestInstrumentation || prepared.expectedByteCount <= 4096 else { return }
        guard try fileContentsMatch(descriptor: prepared.descriptor, bytes: prepared.expectedBytes) else {
            throw WorkspaceAnchoredFileSystemError.changedContent
        }
        let after = try regularFileMetadata(descriptor: prepared.descriptor)
        guard before == after else { throw WorkspaceAnchoredFileSystemError.unstable }
    }

    static func validateExpectedContent(
        descriptor: Int32,
        metadata: WorkspaceCoherentFileMetadata,
        expectedContent: OriginalContent,
        forceRead: Bool
    ) throws {
        let before = try regularFileMetadata(descriptor: descriptor)
        guard before.identity == metadata.identity else { throw WorkspaceAnchoredFileSystemError.changedIdentity }
        guard before.byteCount == metadata.byteCount else { throw WorkspaceAnchoredFileSystemError.changedContent }
        let mtimeChanged = before.modificationSeconds != metadata.modificationSeconds
            || before.modificationNanoseconds != metadata.modificationNanoseconds
        if !forceRead, !mtimeChanged, metadata.byteCount > 4096 { return }
        let matches = try expectedContent.matches(descriptor: descriptor)
        let after = try regularFileMetadata(descriptor: descriptor)
        guard before == after else { throw WorkspaceAnchoredFileSystemError.unstable }
        guard matches else { throw WorkspaceAnchoredFileSystemError.changedContent }
    }

    private static func validateCommittedExisting(
        _ context: ExistingWriteContext,
        displacedEntry: DirectoryEntryIdentity
    ) throws {
        let commit = context.commit
        try checkCancellation()
        try commit.validateNamespaces()
        try validateNameStillReferencesDescriptor(
            parentDescriptor: commit.parentDescriptor, leaf: commit.leaf, metadata: commit.prepared.metadata
        )
        try validatePreparedContent(commit.prepared, hooks: commit.hooks)
        try validateNameStillReferencesEntry(
            parentDescriptor: commit.staging.descriptor, leaf: commit.prepared.name, entry: displacedEntry
        )
        if let expected = context.expectedContent {
            try validateExpectedContent(
                descriptor: context.originalDescriptor, metadata: context.originalMetadata,
                expectedContent: expected, forceRead: commit.hooks.hasTestInstrumentation
            )
        }
    }

    private static func validateCommittedLeaf(_ context: WriteCommitContext) throws {
        try checkCancellation()
        try context.chain.validateNamespace()
        try validateNameStillReferencesDescriptor(
            parentDescriptor: context.parentDescriptor, leaf: context.leaf, metadata: context.prepared.metadata
        )
        try validatePreparedContent(context.prepared, hooks: context.hooks)
    }

    private static func injectedError(from hooks: Hooks, at call: InjectedCall) -> WorkspaceAnchoredFileSystemError? {
        do { try hooks.check(call); return nil } catch { return normalizedError(error) }
    }

    static func withSeparateStaging<T>(
        for location: WorkspaceFileSystemLocation,
        parentDescriptor: Int32,
        hooks: Hooks,
        _ body: (WriteStaging) throws -> T
    ) throws -> T {
        let directoryURL: URL
        let authority: WorkspaceFileSystemRootAuthority
        do {
            directoryURL = try hooks.itemReplacementDirectory(for: location.fileURL)
            authority = try WorkspaceFileSystemRootAuthority(rootURL: directoryURL)
        } catch {
            throw WorkspaceAnchoredFileSystemError.writeNotPermitted
        }
        let parentIdentity = try directoryDescriptorIdentity(parentDescriptor)
        guard authority.physicalIdentity != parentIdentity else {
            throw WorkspaceAnchoredFileSystemError.writeNotPermitted
        }
        defer { removeEmptyStagingDirectory(at: authority.canonicalRootURL, identity: authority.physicalIdentity) }
        guard authority.physicalIdentity.device == parentIdentity.device else {
            throw WorkspaceAnchoredFileSystemError.writeNotPermitted
        }
        let anchor = try WorkspaceFileSystemLocation(rootAuthority: authority, relativePath: "staging")
        return try withAnchoredParent(at: anchor, hooks: .production) { chain, descriptor, _ in
            hooks.emit(.separateStagingAnchored)
            return try body(WriteStaging(
                chain: chain, descriptor: descriptor, anchor: anchor, isSeparateDirectory: true
            ))
        }
    }

    private static func removeEmptyStagingDirectory(at url: URL, identity: WorkspaceFileSystemIdentity) {
        guard let path = try? WorkspaceLiteralFileURL.absolutePath(of: url) else { return }
        var status = stat()
        guard path.withCStringPreservingErrno({ Darwin.fstatat(AT_FDCWD, $0, &status, AT_SYMLINK_NOFOLLOW_ANY) }) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              DarwinFS.identity(from: status) == identity
        else { return }
        _ = path.withCStringPreservingErrno { Darwin.unlinkat(AT_FDCWD, $0, AT_REMOVEDIR | AT_SYMLINK_NOFOLLOW_ANY) }
    }

    static func secureRename(
        parentDescriptor: Int32, from source: String, to destination: String, flags: UInt32
    ) -> Int32 {
        secureRename(from: parentDescriptor, source, to: parentDescriptor, destination, flags: flags)
    }

    static func secureRename(
        from sourceDescriptor: Int32,
        _ source: String,
        to destinationDescriptor: Int32,
        _ destination: String,
        flags: UInt32
    ) -> Int32 {
        source.withCStringPreservingErrno { src in
            destination.withCStringPreservingErrno { dst in
                Darwin.renameatx_np(
                    sourceDescriptor, src, destinationDescriptor, dst, flags | UInt32(RENAME_NOFOLLOW_ANY)
                )
            }
        }
    }

    static func unlink(parentDescriptor: Int32, name: String) -> Int32 {
        name.withCStringPreservingErrno { Darwin.unlinkat(parentDescriptor, $0, 0) }
    }

    static func syncDirectory(_ descriptor: Int32) throws {
        guard DarwinFS.syncDescriptor(descriptor) == 0 else { throw WorkspaceAnchoredFileSystemError.durabilityFailed }
    }
}
