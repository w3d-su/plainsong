import Darwin
import Foundation

extension WorkspaceAnchoredFileSystem {
    enum WriteSource {
        case text(String)
        case bytes(Data)
        case prepared(WorkspacePreparedMarkdownSave)

        func snapshot() -> (Data, String) {
            switch self {
            case let .text(text):
                let bytes = Data(text.utf8)
                return (bytes, SHA256Hex.digest(of: bytes))
            case let .bytes(data):
                let bytes = data.withUnsafeBytes { Data($0) }
                return (bytes, SHA256Hex.digest(of: bytes))
            case let .prepared(save):
                return (save.bytes, save.digest)
            }
        }

        func originalContent(matching digest: String) -> OriginalContent {
            if case let .prepared(save) = self, let previous = save.previous, previous.sha256Digest == digest {
                return .text(previous)
            }
            return .digest(digest)
        }
    }

    enum WriteTarget {
        case existing(
            descriptor: Int32,
            metadata: WorkspaceCoherentFileMetadata,
            permissions: mode_t,
            expectedContent: OriginalContent?
        )
        case missing
    }

    struct WriteStaging {
        let chain: DirectoryDescriptorChain
        let descriptor: Int32
        let anchor: WorkspaceFileSystemLocation
        let isSeparateDirectory: Bool

        static func sibling(
            of location: WorkspaceFileSystemLocation,
            chain: DirectoryDescriptorChain,
            parentDescriptor: Int32
        ) -> WriteStaging {
            WriteStaging(chain: chain, descriptor: parentDescriptor, anchor: location, isSeparateDirectory: false)
        }

        func location(named name: String) -> WorkspaceFileSystemLocation? {
            anchor.sibling(named: name)
        }

        func validateNamespace(destination chain: DirectoryDescriptorChain) throws {
            try chain.validateNamespace()
            if isSeparateDirectory { try self.chain.validateNamespace() }
        }
    }

    struct PreparedWrite {
        let descriptor: Int32
        let name: String
        let location: WorkspaceFileSystemLocation
        let metadata: WorkspaceCoherentFileMetadata
        let expectedByteCount: Int64
        let expectedSHA256Digest: String
        let expectedBytes: Data
    }

    struct TemporaryPreparationError: Error {
        let reason: WorkspaceAnchoredFileSystemError
        let name: String
        let location: WorkspaceFileSystemLocation
        let descriptor: Int32
        let expectedIdentity: WorkspaceFileSystemIdentity?
        let expectedByteCount: Int64
        let expectedSHA256Digest: String
    }

    struct WriteCommitContext {
        let prepared: PreparedWrite
        let staging: WriteStaging
        let location: WorkspaceFileSystemLocation
        let chain: DirectoryDescriptorChain
        let parentDescriptor: Int32
        let leaf: String
        let hooks: Hooks

        var artifactRemovalContext: ArtifactRemovalContext {
            ArtifactRemovalContext(chain: staging.chain, parentDescriptor: staging.descriptor, hooks: hooks)
        }

        var destinationRemovalContext: ArtifactRemovalContext {
            ArtifactRemovalContext(chain: chain, parentDescriptor: parentDescriptor, hooks: hooks)
        }

        func validateNamespaces() throws {
            try staging.validateNamespace(destination: chain)
        }

        func swapStagedNameWithLeaf() -> Int32 {
            WorkspaceAnchoredFileSystem.secureRename(
                from: staging.descriptor, prepared.name, to: parentDescriptor, leaf, flags: UInt32(RENAME_SWAP)
            )
        }
    }

    struct ExistingWriteContext {
        let originalDescriptor: Int32
        let originalMetadata: WorkspaceCoherentFileMetadata
        let expectedContent: OriginalContent?
        let commit: WriteCommitContext
    }

    private struct SiblingStagingRefused: Error {}

    static func write(
        _ source: WriteSource,
        to location: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceNoFollowFileWriteExpectation,
        parentExpectation: WorkspaceItemMutationExpectation? = nil,
        hooks: Hooks
    ) -> WorkspaceFileWriteOutcome {
        do {
            return try withAnchoredParent(at: location, hooks: hooks) { chain, parent, leaf in
                if let parentExpectation {
                    try validateDirectoryMutationExpectation(parentDescriptor: parent, expectation: parentExpectation)
                    try chain.validateNamespace()
                }
                return try performWrite(
                    source, to: location, expectation: expectation,
                    chain: chain, parentDescriptor: parent, leaf: leaf, hooks: hooks
                )
            }
        } catch {
            return notCommitted(reason: normalizedError(error), artifactState: .none)
        }
    }

    private static func performWrite(
        _ source: WriteSource,
        to location: WorkspaceFileSystemLocation,
        expectation: WorkspaceNoFollowFileWriteExpectation,
        chain: DirectoryDescriptorChain,
        parentDescriptor: Int32,
        leaf: String,
        hooks: Hooks
    ) throws -> WorkspaceFileWriteOutcome {
        let target: WriteTarget
        do {
            target = try openWriteTarget(
                parentDescriptor: parentDescriptor, leaf: leaf, expectation: expectation, source: source
            )
        } catch {
            return notCommitted(reason: normalizedError(error), artifactState: .none)
        }
        defer { if case let .existing(fd, _, _, _) = target { Darwin.close(fd) } }
        if let refusal = volumeRefusal(for: target, parentDescriptor: parentDescriptor, hooks: hooks) {
            return notCommitted(reason: refusal, artifactState: .none)
        }
        do {
            return try performStagedWrite(
                source, target: target,
                staging: .sibling(of: location, chain: chain, parentDescriptor: parentDescriptor),
                location: location, chain: chain, parentDescriptor: parentDescriptor, leaf: leaf, hooks: hooks
            )
        } catch is SiblingStagingRefused {
            do {
                return try withSeparateStaging(for: location, parentDescriptor: parentDescriptor,
                                               hooks: hooks)
                { staging in
                    try performStagedWrite(
                        source, target: target, staging: staging,
                        location: location, chain: chain, parentDescriptor: parentDescriptor, leaf: leaf, hooks: hooks
                    )
                }
            } catch {
                return notCommitted(reason: normalizedError(error), artifactState: .none)
            }
        }
    }

    private static func performStagedWrite(
        _ source: WriteSource,
        target: WriteTarget,
        staging: WriteStaging,
        location: WorkspaceFileSystemLocation,
        chain: DirectoryDescriptorChain,
        parentDescriptor: Int32,
        leaf: String,
        hooks: Hooks
    ) throws -> WorkspaceFileWriteOutcome {
        let removalContext = ArtifactRemovalContext(
            chain: staging.chain,
            parentDescriptor: staging.descriptor,
            hooks: hooks
        )
        let postCleanup = PostCleanupDestinationContext(
            target: target, location: location, chain: chain, parentDescriptor: parentDescriptor, leaf: leaf
        )
        let prepared: PreparedWrite
        do {
            prepared = try prepareTemporaryWrite(source, target: target, staging: staging, hooks: hooks)
        } catch let refusal as SiblingStagingRefused {
            throw refusal
        } catch let error as TemporaryPreparationError {
            defer { Darwin.close(error.descriptor) }
            let state = removeArtifact(
                named: error.name, location: error.location, expectedIdentity: error.expectedIdentity,
                borrowedDescriptor: error.descriptor, context: removalContext, unlinkCall: .cleanupTemporary
            )
            return postCleanupOutcome(
                reason: error.reason, artifactState: state, prepared: PreparedRecoveryMaterial(error),
                context: postCleanup
            )
        } catch {
            return notCommitted(reason: normalizedError(error), artifactState: .none)
        }
        defer { Darwin.close(prepared.descriptor) }

        do {
            try staging.validateNamespace(destination: chain)
            hooks.emit(.namespaceValidated)
            try validatePreparedWrite(prepared, parentDescriptor: staging.descriptor, hooks: hooks)
            switch target {
            case let .existing(_, metadata, _, _):
                try validateNameStillReferencesDescriptor(
                    parentDescriptor: parentDescriptor,
                    leaf: leaf,
                    metadata: metadata
                )
            case .missing:
                try validateMissingName(parentDescriptor: parentDescriptor, leaf: leaf)
            }
            try checkCancellation()
        } catch {
            let state = removeArtifact(
                named: prepared.name, location: prepared.location, expectedIdentity: prepared.metadata.identity,
                borrowedDescriptor: prepared.descriptor, context: removalContext, unlinkCall: .cleanupTemporary
            )
            return postCleanupOutcome(
                reason: normalizedError(error), artifactState: state, prepared: PreparedRecoveryMaterial(prepared),
                context: postCleanup
            )
        }

        let commit = WriteCommitContext(
            prepared: prepared, staging: staging, location: location,
            chain: chain, parentDescriptor: parentDescriptor, leaf: leaf, hooks: hooks
        )
        switch target {
        case let .existing(fd, metadata, _, expectedContent):
            return commitExistingWrite(ExistingWriteContext(
                originalDescriptor: fd, originalMetadata: metadata, expectedContent: expectedContent, commit: commit
            ))
        case .missing:
            return commitMissingWrite(commit)
        }
    }

    private static func openWriteTarget(
        parentDescriptor: Int32,
        leaf: String,
        expectation: WorkspaceNoFollowFileWriteExpectation,
        source: WriteSource
    ) throws -> WriteTarget {
        switch expectation {
        case let .existing(identity):
            return try openExistingTarget(
                parent: parentDescriptor,
                leaf: leaf,
                expectedIdentity: identity,
                expectedContent: nil
            )
        case let .existingContent(identity, digest):
            return try openExistingTarget(
                parent: parentDescriptor, leaf: leaf, expectedIdentity: identity,
                expectedContent: source.originalContent(matching: digest)
            )
        case .missing:
            try validateMissingName(parentDescriptor: parentDescriptor, leaf: leaf)
            return .missing
        case .existingOrMissing:
            do {
                return try openExistingDescriptor(
                    parent: parentDescriptor,
                    leaf: leaf,
                    requiresReadAccess: false,
                    expectedContent: nil
                )
            } catch WorkspaceAnchoredFileSystemError.missing {
                return .missing
            }
        }
    }

    private static func openExistingTarget(
        parent: Int32,
        leaf: String,
        expectedIdentity: WorkspaceFileSystemIdentity,
        expectedContent: OriginalContent?
    ) throws -> WriteTarget {
        let target = try openExistingDescriptor(
            parent: parent, leaf: leaf, requiresReadAccess: expectedContent != nil, expectedContent: expectedContent
        )
        guard case let .existing(fd, metadata, _, _) = target else { throw WorkspaceAnchoredFileSystemError.missing }
        guard metadata.identity == expectedIdentity else {
            Darwin.close(fd)
            throw WorkspaceAnchoredFileSystemError.changedIdentity
        }
        do {
            if let expectedContent {
                try validateExpectedContent(
                    descriptor: fd,
                    metadata: metadata,
                    expectedContent: expectedContent,
                    forceRead: true
                )
            }
            try validateNameStillReferencesDescriptor(parentDescriptor: parent, leaf: leaf, metadata: metadata)
            return target
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    private static func openExistingDescriptor(
        parent: Int32,
        leaf: String,
        requiresReadAccess: Bool,
        expectedContent: OriginalContent?
    ) throws -> WriteTarget {
        try requireSingleComponent(leaf)
        // Prefer O_RDONLY so flistxattr/acl_get_fd_np/fgetattrlist preserve metadata reliably;
        // fall back to O_EVTONLY only when read permission is denied and content verification is off.
        let baseFlags = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        var raw = leaf.withCStringPreservingErrno { Darwin.openat(parent, $0, O_RDONLY | baseFlags) }
        if raw < 0, !requiresReadAccess, errno == EACCES || errno == EPERM {
            raw = leaf.withCStringPreservingErrno { Darwin.openat(parent, $0, O_EVTONLY | baseFlags) }
        }
        guard let fd = OwnedFD(taking: raw) else {
            throw errorForFailedOpen(parentDescriptor: parent, component: leaf)
        }
        var status = stat()
        guard Darwin.fstat(fd.rawValue, &status) == 0 else { throw WorkspaceAnchoredFileSystemError.unreadable }
        guard DarwinFS.isRegularFile(status) else { throw WorkspaceAnchoredFileSystemError.notRegularFile }
        let metadata = DarwinFS.metadata(from: status)
        try validateNameStillReferencesDescriptor(parentDescriptor: parent, leaf: leaf, metadata: metadata)
        return .existing(
            descriptor: fd.takeRawValue(),
            metadata: metadata,
            permissions: mode_t(status.st_mode & mode_t(0o777)),
            expectedContent: expectedContent
        )
    }

    private static func prepareTemporaryWrite(
        _ source: WriteSource,
        target: WriteTarget,
        staging: WriteStaging,
        hooks: Hooks
    ) throws -> PreparedWrite {
        let name = ".plainsong-write-\(UUID().uuidString).tmp"
        if !staging.isSeparateDirectory, hooks.injectedFailure?(.createSiblingTemporary) != nil {
            throw SiblingStagingRefused()
        }
        let mode = switch target {
        case .existing: mode_t(S_IRUSR | S_IWUSR)
        case .missing: mode_t(0o666)
        }
        let raw = name.withCStringPreservingErrno {
            Darwin.openat(staging.descriptor, $0, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode)
        }
        let createError = errno
        guard raw >= 0 else {
            if !staging.isSeparateDirectory, createError == EPERM || createError == EACCES {
                throw SiblingStagingRefused()
            }
            throw writeFailure(errorNumber: createError, otherwise: .unreadable)
        }
        guard let artifactLocation = staging.location(named: name) else {
            _ = unlink(parentDescriptor: staging.descriptor, name: name)
            Darwin.close(raw)
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        let (expectedBytes, expectedDigest) = source.snapshot()
        let expectedByteCount = Int64(expectedBytes.count)
        let createdMetadata: WorkspaceCoherentFileMetadata
        do {
            createdMetadata = try regularFileMetadata(descriptor: raw)
        } catch {
            throw TemporaryPreparationError(
                reason: normalizedError(error), name: name, location: artifactLocation,
                descriptor: raw, expectedIdentity: nil, expectedByteCount: expectedByteCount,
                expectedSHA256Digest: expectedDigest
            )
        }
        hooks.emit(.temporaryFileCreated)

        do {
            guard Darwin.ftruncate(raw, 0) == 0 else { throw writeFailure(errorNumber: errno, otherwise: .unreadable) }
            try DarwinFS.writeAllBytes(expectedBytes, descriptor: raw)
            if case let .existing(originalFD, _, permissions, _) = target {
                guard Darwin.fchmod(raw, permissions) == 0 else {
                    throw writeFailure(errorNumber: errno, otherwise: .unreadable)
                }
                DarwinFS.copyPreservedMetadata(from: originalFD, to: raw)
            }
            guard DarwinFS.syncDescriptor(raw) == 0 else {
                throw writeFailure(errorNumber: errno, otherwise: .durabilityFailed)
            }
            let metadata = try regularFileMetadata(descriptor: raw)
            guard metadata.identity == createdMetadata.identity
            else { throw WorkspaceAnchoredFileSystemError.changedIdentity }
            guard metadata.byteCount == expectedByteCount else { throw WorkspaceAnchoredFileSystemError.changedContent }
            if hooks.hasTestInstrumentation {
                guard try fileContentsMatch(descriptor: raw, bytes: expectedBytes) else {
                    throw WorkspaceAnchoredFileSystemError.changedContent
                }
            }
            try checkCancellation()
            hooks.emit(.temporaryFilePrepared)
            return PreparedWrite(
                descriptor: raw, name: name, location: artifactLocation, metadata: metadata,
                expectedByteCount: expectedByteCount, expectedSHA256Digest: expectedDigest, expectedBytes: expectedBytes
            )
        } catch {
            throw TemporaryPreparationError(
                reason: normalizedError(error), name: name, location: artifactLocation,
                descriptor: raw, expectedIdentity: createdMetadata.identity,
                expectedByteCount: expectedByteCount, expectedSHA256Digest: expectedDigest
            )
        }
    }
}
