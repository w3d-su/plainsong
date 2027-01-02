import CryptoKit
import Darwin
import Foundation

extension WorkspaceAnchoredFileSystem {
    enum WriteTarget {
        case existing(
            descriptor: Int32,
            metadata: WorkspaceCoherentFileMetadata,
            permissions: mode_t,
            expectedContent: OriginalContent?
        )
        case missing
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

    struct ArtifactRemovalContext {
        let chain: DirectoryDescriptorChain
        let parentDescriptor: Int32
        let hooks: Hooks
    }

    struct ArtifactRemovalResult {
        let state: WorkspaceFileWriteArtifactState
        let failureReason: WorkspaceAnchoredFileSystemError?
    }

    struct ArtifactCleanupRequest {
        let name: String
        let location: WorkspaceFileSystemLocation
        let expectedIdentity: WorkspaceFileSystemIdentity
        let borrowedDescriptor: Int32?
        let context: ArtifactRemovalContext
        let unlinkCall: InjectedCall
        let syncCall: InjectedCall
        /// The writer created this inode, so its access list may be changed to allow removal. A
        /// displaced original may have other hard links, which share the list.
        let isTemporaryFile: Bool
    }

    struct QuarantinedArtifact {
        let request: ArtifactCleanupRequest
        let name: String
        let location: WorkspaceFileSystemLocation
    }

    enum ArtifactQuarantineOutcome {
        case quarantined(QuarantinedArtifact)
        case failed(ArtifactRemovalResult)
    }

    struct WriteCommitContext {
        let prepared: PreparedWrite
        let staging: WriteStaging
        let location: WorkspaceFileSystemLocation
        let chain: DirectoryDescriptorChain
        let parentDescriptor: Int32
        let leaf: String
        let hooks: Hooks

        /// Staged names (the prepared file, and the displaced original after a swap).
        var artifactRemovalContext: ArtifactRemovalContext {
            ArtifactRemovalContext(
                chain: staging.chain,
                parentDescriptor: staging.descriptor,
                hooks: hooks
            )
        }
    }

    struct ExistingWriteContext {
        let originalDescriptor: Int32
        let originalMetadata: WorkspaceCoherentFileMetadata
        let expectedContent: OriginalContent?
        let commit: WriteCommitContext
    }

    static func openWriteTarget(
        parentDescriptor: Int32,
        leaf: String,
        expectation: WorkspaceNoFollowFileWriteExpectation,
        source: WriteSource
    ) throws -> WriteTarget {
        switch expectation {
        case let .existing(identity):
            return try openExistingWriteTarget(
                parentDescriptor: parentDescriptor,
                leaf: leaf,
                expectedIdentity: identity,
                expectedContent: nil
            )
        case let .existingContent(identity, digest):
            return try openExistingWriteTarget(
                parentDescriptor: parentDescriptor,
                leaf: leaf,
                expectedIdentity: identity,
                expectedContent: source.originalContent(matching: digest)
            )
        case .missing:
            try validateMissingName(parentDescriptor: parentDescriptor, leaf: leaf)
            return .missing
        case .existingOrMissing:
            do {
                return try existingWriteTarget(
                    parentDescriptor: parentDescriptor,
                    leaf: leaf,
                    requiresReadAccess: false,
                    expectedContent: nil
                )
            } catch WorkspaceAnchoredFileSystemError.missing {
                return .missing
            }
        }
    }

    static func openExistingWriteTarget(
        parentDescriptor: Int32,
        leaf: String,
        expectedIdentity: WorkspaceFileSystemIdentity,
        expectedContent: OriginalContent?
    ) throws -> WriteTarget {
        let target = try existingWriteTarget(
            parentDescriptor: parentDescriptor,
            leaf: leaf,
            requiresReadAccess: expectedContent != nil,
            expectedContent: expectedContent
        )
        guard case let .existing(descriptor, metadata, _, _) = target else {
            throw WorkspaceAnchoredFileSystemError.missing
        }
        guard metadata.identity == expectedIdentity else {
            Darwin.close(descriptor)
            throw WorkspaceAnchoredFileSystemError.changedIdentity
        }
        do {
            if let expectedContent {
                try validateExpectedContent(
                    descriptor: descriptor,
                    metadata: metadata,
                    expectedContent: expectedContent
                )
            }
            try validateNameStillReferencesDescriptor(
                parentDescriptor: parentDescriptor,
                leaf: leaf,
                metadata: metadata
            )
            return target
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    static func existingWriteTarget(
        parentDescriptor: Int32,
        leaf: String,
        requiresReadAccess: Bool,
        expectedContent: OriginalContent?
    ) throws -> WriteTarget {
        let descriptor = try openFile(
            parentDescriptor: parentDescriptor,
            leaf: leaf,
            flags: (requiresReadAccess ? O_RDONLY : O_EVTONLY) |
                O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        )
        do {
            var status = stat()
            guard Darwin.fstat(descriptor, &status) == 0 else {
                throw WorkspaceAnchoredFileSystemError.unreadable
            }
            guard WorkspaceCoherentFileReader.isRegularFile(status) else {
                throw WorkspaceAnchoredFileSystemError.notRegularFile
            }
            let metadata = WorkspaceCoherentFileReader.metadata(from: status)
            try validateNameStillReferencesDescriptor(
                parentDescriptor: parentDescriptor,
                leaf: leaf,
                metadata: metadata
            )
            // Preserve only the rwx bits. `fchmod` would otherwise carry a replaced file's
            // setuid, setgid, and sticky bits onto the new inode; Export applies the same mask.
            return .existing(
                descriptor: descriptor,
                metadata: metadata,
                permissions: mode_t(status.st_mode & mode_t(0o777)),
                expectedContent: expectedContent
            )
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    static func closeWriteTarget(_ target: WriteTarget) {
        if case let .existing(descriptor, _, _, _) = target {
            Darwin.close(descriptor)
        }
    }

    static func prepareTemporaryWrite(
        _ source: WriteSource,
        target: WriteTarget,
        staging: WriteStaging,
        hooks: Hooks
    ) throws -> PreparedWrite {
        let name = ".plainsong-write-\(UUID().uuidString).tmp"
        if !staging.isSeparateDirectory, hooks.injectedFailure?(.createSiblingTemporary) != nil {
            throw SiblingStagingRefused()
        }
        // `0600` for a replacement, `0666` under the umask for a new file.
        let descriptor = name.withCStringPreservingErrno {
            Darwin.openat(
                staging.descriptor,
                $0,
                O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                stagingCreationMode(for: target)
            )
        }
        let createError = errno
        guard descriptor >= 0,
              let artifactLocation = staging.location(named: name)
        else {
            if descriptor >= 0 {
                Darwin.close(descriptor)
                throw WorkspaceAnchoredFileSystemError.unreadable
            }
            // Nothing was created, so a refused sibling can be retried in a separate directory.
            if !staging.isSeparateDirectory, isSiblingStagingRefusal(createError) {
                throw SiblingStagingRefused()
            }
            throw writeFailure(errorNumber: createError, otherwise: .unreadable)
        }
        let (expectedBytes, expectedDigest) = source.snapshot()
        let expectedByteCount = Int64(expectedBytes.count)
        let createdMetadata: WorkspaceCoherentFileMetadata
        do {
            createdMetadata = try regularFileMetadata(descriptor: descriptor)
        } catch {
            throw TemporaryPreparationError(
                reason: normalizedError(error),
                name: name,
                location: artifactLocation,
                descriptor: descriptor,
                expectedIdentity: nil,
                expectedByteCount: expectedByteCount,
                expectedSHA256Digest: expectedDigest
            )
        }
        hooks.emit(.temporaryFileCreated)

        do {
            guard Darwin.ftruncate(descriptor, 0) == 0 else {
                throw writeFailure(errorNumber: errno, otherwise: .unreadable)
            }
            try writeAllBytes(expectedBytes, descriptor: descriptor)
            guard Darwin.fsync(descriptor) == 0 else {
                throw writeFailure(errorNumber: errno, otherwise: .durabilityFailed)
            }
            try validatePreparedContent(
                descriptor: descriptor,
                identity: createdMetadata.identity,
                expectedByteCount: expectedByteCount,
                expectedDigest: expectedDigest,
                expectedBytes: expectedBytes
            )
            if case let .existing(originalDescriptor, _, permissions, _) = target {
                guard Darwin.fchmod(descriptor, permissions) == 0 else {
                    throw writeFailure(errorNumber: errno, otherwise: .unreadable)
                }
                copyPreservedMetadata(from: originalDescriptor, to: descriptor)
            }
            guard Darwin.fsync(descriptor) == 0 else {
                throw writeFailure(errorNumber: errno, otherwise: .durabilityFailed)
            }
            try validatePreparedContent(
                descriptor: descriptor,
                identity: createdMetadata.identity,
                expectedByteCount: expectedByteCount,
                expectedDigest: expectedDigest,
                expectedBytes: expectedBytes
            )
            try checkCancellation()
            let metadata = try regularFileMetadata(descriptor: descriptor)
            hooks.emit(.temporaryFilePrepared)
            return PreparedWrite(
                descriptor: descriptor,
                name: name,
                location: artifactLocation,
                metadata: metadata,
                expectedByteCount: expectedByteCount,
                expectedSHA256Digest: expectedDigest,
                expectedBytes: expectedBytes
            )
        } catch {
            throw TemporaryPreparationError(
                reason: normalizedError(error),
                name: name,
                location: artifactLocation,
                descriptor: descriptor,
                expectedIdentity: createdMetadata.identity,
                expectedByteCount: expectedByteCount,
                expectedSHA256Digest: expectedDigest
            )
        }
    }

    static func validatePreparedContent(_ prepared: PreparedWrite) throws {
        try validatePreparedContent(
            descriptor: prepared.descriptor,
            identity: prepared.metadata.identity,
            expectedByteCount: prepared.expectedByteCount,
            expectedDigest: prepared.expectedSHA256Digest,
            expectedBytes: prepared.expectedBytes
        )
    }

    static func validatePreparedContent(
        descriptor: Int32,
        identity: WorkspaceFileSystemIdentity,
        expectedByteCount: Int64,
        expectedDigest: String,
        expectedBytes: Data? = nil
    ) throws {
        let before = try regularFileMetadata(descriptor: descriptor)
        guard before.identity == identity else {
            throw WorkspaceAnchoredFileSystemError.changedIdentity
        }
        guard before.byteCount == expectedByteCount else {
            throw WorkspaceAnchoredFileSystemError.changedContent
        }
        let matches = try expectedBytes.map { try fileContentsMatch(descriptor: descriptor, bytes: $0) }
            ?? (sha256Digest(descriptor: descriptor) == expectedDigest)
        let after = try regularFileMetadata(descriptor: descriptor)
        guard before == after else {
            throw WorkspaceAnchoredFileSystemError.unstable
        }
        guard matches else {
            throw WorkspaceAnchoredFileSystemError.changedContent
        }
    }

    static func sha256Digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func validateExpectedContent(
        descriptor: Int32,
        metadata: WorkspaceCoherentFileMetadata,
        expectedContent: OriginalContent
    ) throws {
        let before = try regularFileMetadata(descriptor: descriptor)
        let matches = try expectedContent.matches(descriptor: descriptor)
        let after = try regularFileMetadata(descriptor: descriptor)
        guard before == after, after == metadata else {
            throw WorkspaceAnchoredFileSystemError.unstable
        }
        guard matches else {
            throw WorkspaceAnchoredFileSystemError.changedContent
        }
    }

    static func validateExpectedContentAfterSwap(
        descriptor: Int32,
        originalMetadata: WorkspaceCoherentFileMetadata,
        expectedContent: OriginalContent
    ) throws {
        let before = try regularFileMetadata(descriptor: descriptor)
        guard before.identity == originalMetadata.identity else {
            throw WorkspaceAnchoredFileSystemError.changedIdentity
        }
        guard before.byteCount == originalMetadata.byteCount else {
            throw WorkspaceAnchoredFileSystemError.changedContent
        }
        let matches = try expectedContent.matches(descriptor: descriptor)
        let after = try regularFileMetadata(descriptor: descriptor)
        guard before == after else { throw WorkspaceAnchoredFileSystemError.unstable }
        guard matches else {
            throw WorkspaceAnchoredFileSystemError.changedContent
        }
    }

    static func secureRename(
        parentDescriptor: Int32,
        from source: String,
        to destination: String,
        flags: UInt32
    ) -> Int32 {
        secureRename(from: parentDescriptor, source, to: parentDescriptor, destination, flags: flags)
    }

    static func unlink(parentDescriptor: Int32, name: String) -> Int32 {
        name.withCStringPreservingErrno { Darwin.unlinkat(parentDescriptor, $0, 0) }
    }

    static func syncDirectory(_ descriptor: Int32) throws {
        guard Darwin.fsync(descriptor) == 0 else {
            throw WorkspaceAnchoredFileSystemError.durabilityFailed
        }
    }
}
