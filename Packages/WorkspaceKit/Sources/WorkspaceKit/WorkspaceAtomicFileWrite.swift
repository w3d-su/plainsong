import Darwin
import Foundation

extension WorkspaceAnchoredFileSystem {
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
                let request = AnchoredWriteRequest(
                    source: source,
                    location: location,
                    expectation: expectation,
                    chain: chain,
                    parentDescriptor: parent,
                    leaf: leaf,
                    hooks: hooks
                )
                return try performWrite(request)
            }
        } catch {
            return notCommitted(reason: normalizedError(error), artifactState: .none)
        }
    }

    private static func performWrite(_ request: AnchoredWriteRequest) throws -> WorkspaceFileWriteOutcome {
        let target: WriteTarget
        do {
            target = try openWriteTarget(
                parentDescriptor: request.parentDescriptor,
                leaf: request.leaf,
                expectation: request.expectation,
                source: request.source
            )
        } catch {
            return notCommitted(reason: normalizedError(error), artifactState: .none)
        }
        defer { if case let .existing(fd, _, _, _) = target { Darwin.close(fd) } }
        if let refusal = volumeRefusal(for: target, parentDescriptor: request.parentDescriptor, hooks: request.hooks) {
            return notCommitted(reason: refusal, artifactState: .none)
        }
        do {
            let siblingStaging = WriteStaging.sibling(
                of: request.location, chain: request.chain, parentDescriptor: request.parentDescriptor
            )
            return try performStagedWrite(request, target: target, staging: siblingStaging)
        } catch is SiblingStagingRefused {
            do {
                return try withSeparateStaging(
                    for: request.location,
                    parentDescriptor: request.parentDescriptor,
                    hooks: request.hooks
                ) { staging in
                    try performStagedWrite(request, target: target, staging: staging)
                }
            } catch {
                return notCommitted(reason: normalizedError(error), artifactState: .none)
            }
        }
    }

    private static func performStagedWrite(
        _ request: AnchoredWriteRequest,
        target: WriteTarget,
        staging: WriteStaging
    ) throws -> WorkspaceFileWriteOutcome {
        let removalContext = ArtifactRemovalContext(
            chain: staging.chain, parentDescriptor: staging.descriptor, hooks: request.hooks
        )
        let postCleanup = PostCleanupDestinationContext(
            target: target, location: request.location, chain: request.chain,
            parentDescriptor: request.parentDescriptor, leaf: request.leaf
        )
        let prepared: PreparedWrite
        do {
            prepared = try prepareTemporaryWrite(request.source, target: target, staging: staging, hooks: request.hooks)
        } catch let refusal as SiblingStagingRefused {
            throw refusal
        } catch let error as TemporaryPreparationError {
            defer { Darwin.close(error.descriptor) }
            let artifact = ArtifactRemovalTarget(
                name: error.name, location: error.location,
                expectedIdentity: error.expectedIdentity, borrowedDescriptor: error.descriptor
            )
            return cleanupStagedFailure(
                artifact: artifact, reason: error.reason, prepared: PreparedRecoveryMaterial(error),
                removalContext: removalContext, postCleanup: postCleanup
            )
        } catch {
            return notCommitted(reason: normalizedError(error), artifactState: .none)
        }
        defer { Darwin.close(prepared.descriptor) }

        do {
            try validateBeforeCommit(prepared, request: request, target: target, staging: staging)
        } catch {
            let artifact = ArtifactRemovalTarget(
                name: prepared.name, location: prepared.location,
                expectedIdentity: prepared.metadata.identity, borrowedDescriptor: prepared.descriptor
            )
            return cleanupStagedFailure(
                artifact: artifact, reason: normalizedError(error), prepared: PreparedRecoveryMaterial(prepared),
                removalContext: removalContext, postCleanup: postCleanup
            )
        }

        return commitPreparedWrite(prepared, request: request, target: target, staging: staging)
    }

    private static func cleanupStagedFailure(
        artifact: ArtifactRemovalTarget,
        reason: WorkspaceAnchoredFileSystemError,
        prepared: PreparedRecoveryMaterial,
        removalContext: ArtifactRemovalContext,
        postCleanup: PostCleanupDestinationContext
    ) -> WorkspaceFileWriteOutcome {
        let state = removeArtifact(artifact, context: removalContext, unlinkCall: .cleanupTemporary)
        return postCleanupOutcome(reason: reason, artifactState: state, prepared: prepared, context: postCleanup)
    }

    private static func validateBeforeCommit(
        _ prepared: PreparedWrite,
        request: AnchoredWriteRequest,
        target: WriteTarget,
        staging: WriteStaging
    ) throws {
        try staging.validateNamespace(destination: request.chain)
        request.hooks.emit(.namespaceValidated)
        try validatePreparedWrite(prepared, parentDescriptor: staging.descriptor, hooks: request.hooks)
        switch target {
        case let .existing(_, metadata, _, _):
            try validateNameStillReferencesDescriptor(
                parentDescriptor: request.parentDescriptor,
                leaf: request.leaf,
                metadata: metadata
            )
        case .missing:
            try validateMissingName(parentDescriptor: request.parentDescriptor, leaf: request.leaf)
        }
        try checkCancellation()
    }

    private static func commitPreparedWrite(
        _ prepared: PreparedWrite,
        request: AnchoredWriteRequest,
        target: WriteTarget,
        staging: WriteStaging
    ) -> WorkspaceFileWriteOutcome {
        let commit = WriteCommitContext(
            prepared: prepared,
            staging: staging,
            location: request.location,
            chain: request.chain,
            parentDescriptor: request.parentDescriptor,
            leaf: request.leaf,
            hooks: request.hooks
        )
        switch target {
        case let .existing(fd, metadata, _, expectedContent):
            return commitExistingWrite(ExistingWriteContext(
                originalDescriptor: fd,
                originalMetadata: metadata,
                expectedContent: expectedContent,
                commit: commit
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
        let created = try createTemporaryFile(source, target: target, staging: staging, hooks: hooks)
        return try populateTemporaryFile(created, target: target, hooks: hooks)
    }

    private static func createTemporaryFile(
        _ source: WriteSource,
        target: WriteTarget,
        staging: WriteStaging,
        hooks: Hooks
    ) throws -> CreatedTemporaryFile {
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
        return CreatedTemporaryFile(
            descriptor: raw, name: name, location: artifactLocation, metadata: createdMetadata,
            expectedBytes: expectedBytes, expectedByteCount: expectedByteCount, expectedDigest: expectedDigest
        )
    }

    private static func populateTemporaryFile(
        _ created: CreatedTemporaryFile,
        target: WriteTarget,
        hooks: Hooks
    ) throws -> PreparedWrite {
        let raw = created.descriptor
        do {
            guard Darwin.ftruncate(raw, 0) == 0 else { throw writeFailure(errorNumber: errno, otherwise: .unreadable) }
            try DarwinFS.writeAllBytes(created.expectedBytes, descriptor: raw)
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
            guard metadata.identity == created.metadata.identity else {
                throw WorkspaceAnchoredFileSystemError.changedIdentity
            }
            guard metadata.byteCount == created.expectedByteCount else {
                throw WorkspaceAnchoredFileSystemError.changedContent
            }
            if hooks.hasTestInstrumentation {
                guard try fileContentsMatch(descriptor: raw, bytes: created.expectedBytes) else {
                    throw WorkspaceAnchoredFileSystemError.changedContent
                }
            }
            try checkCancellation()
            hooks.emit(.temporaryFilePrepared)
            return PreparedWrite(
                descriptor: raw, name: created.name, location: created.location, metadata: metadata,
                expectedByteCount: created.expectedByteCount, expectedSHA256Digest: created.expectedDigest,
                expectedBytes: created.expectedBytes
            )
        } catch {
            throw TemporaryPreparationError(
                reason: normalizedError(error), name: created.name, location: created.location,
                descriptor: raw, expectedIdentity: created.metadata.identity,
                expectedByteCount: created.expectedByteCount, expectedSHA256Digest: created.expectedDigest
            )
        }
    }
}
