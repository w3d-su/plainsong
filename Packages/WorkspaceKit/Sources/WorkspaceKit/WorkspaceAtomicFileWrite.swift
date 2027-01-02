import Darwin
import Foundation

extension WorkspaceAnchoredFileSystem {
    enum WriteSource {
        case text(String), bytes(Data), prepared(WorkspacePreparedMarkdownSave)

        func snapshot() -> (Data, String) {
            switch self {
            case let .text(text):
                let bytes = Data(text.utf8)
                return (bytes, SHA256Hex.digest(of: bytes))
            case let .bytes(data):
                let bytes = data.withUnsafeBytes { Data($0) }
                return (
                    bytes,
                    SHA256Hex.digest(of: bytes)
                )
            case let .prepared(save): return (save.bytes, save.digest)
            }
        }

        func originalContent(matching digest: String) -> OriginalContent {
            if case let .prepared(save) = self, let prev = save.previous, prev.sha256Digest == digest {
                return .text(prev)
            }
            return .digest(digest)
        }
    }

    enum WriteTarget {
        case existing(fd: Int32, meta: WorkspaceCoherentFileMetadata, perms: mode_t, expected: OriginalContent?)
        case missing
    }

    /// The directory that holds a write's temporary file and, after a swap, the displaced
    /// original until cleanup.
    ///
    /// Normally that is the destination's own parent (sibling staging), so publication is a
    /// same-directory `renameatx_np`. A file-only App Sandbox grant (Open panel or Finder "Open
    /// With") covers the file but refuses any new entry in its parent with `EPERM`, while it
    /// still permits a cross-directory `RENAME_SWAP` of the granted leaf. Only when the parent
    /// refuses the sibling create does the write stage in Foundation's item-replacement
    /// directory instead: that directory is captured as its own root authority and anchored
    /// by its own descriptor chain, and every staged-name operation goes through it.
    struct WriteStaging {
        let chain: DirectoryDescriptorChain
        let fd: Int32
        /// A location inside the staging directory; staged entries are its siblings.
        let anchor: WorkspaceFileSystemLocation
        let isSeparate: Bool

        func location(named name: String) -> WorkspaceFileSystemLocation? {
            anchor.sibling(named: name)
        }

        func validate(destination chain: DirectoryDescriptorChain) throws {
            try chain.validateNamespace()
            if isSeparate { try self.chain.validateNamespace() }
        }
    }

    struct PreparedWrite {
        let fd: Int32
        let name: String
        let location: WorkspaceFileSystemLocation
        let meta: WorkspaceCoherentFileMetadata
        let expectedBytes: Data
        let expectedDigest: String
        var byteCount: Int64 {
            Int64(expectedBytes.count)
        }
    }

    struct RecoveryProbe {
        let fd: Int32
        let expectedID: WorkspaceFileSystemIdentity?
        let expectedBytes: Int64
        let expectedDigest: String
    }

    struct WriteDestination {
        let location: WorkspaceFileSystemLocation
        let chain: DirectoryDescriptorChain
        let parent: Int32
        let leaf: String
        let target: WriteTarget
        let hooks: Hooks
    }

    struct WriteSession {
        let dest: WriteDestination
        let staging: WriteStaging
        let prepared: PreparedWrite

        var stagingCleaner: ArtifactCleaner {
            .init(chain: staging.chain, parent: staging.fd, hooks: dest.hooks)
        }

        var destCleaner: ArtifactCleaner {
            .init(chain: dest.chain, parent: dest.parent, hooks: dest.hooks)
        }

        func validateNamespaces() throws {
            try staging.validate(destination: dest.chain)
        }

        func swap() -> Int32 {
            DarwinFS.renameNoFollow(
                from: staging.fd,
                prepared.name,
                to: dest.parent,
                dest.leaf,
                flags: UInt32(RENAME_SWAP)
            )
        }
    }

    /// The destination parent refused a new sibling entry before anything was created.
    private struct SiblingStagingRefused: Error {}
    private struct TempPrepError: Error {
        let reason: WorkspaceAnchoredFileSystemError
        let name: String
        let location: WorkspaceFileSystemLocation
        let probe: RecoveryProbe
    }

    static func write(
        _ source: WriteSource, to location: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceNoFollowFileWriteExpectation,
        parentExpectation: WorkspaceItemMutationExpectation? = nil, hooks: Hooks
    ) -> WorkspaceFileWriteOutcome {
        do {
            return try withAnchoredParent(at: location, hooks: hooks) { chain, parent, leaf in
                if let parentExpectation {
                    try validateDirectoryExpectation(parent, parentExpectation)
                    try chain.validateNamespace()
                }
                let target: WriteTarget
                do { target = try openWriteTarget(parent, leaf, expectation, source) } catch {
                    return notCommitted(normalizedError(error), .none)
                }
                defer { if case let .existing(fd, _, _, _) = target { Darwin.close(fd) } }
                if let refusal = volumeRefusal(for: target, parent: parent, hooks: hooks) {
                    return notCommitted(refusal, .none)
                }
                let dest = WriteDestination(
                    location: location,
                    chain: chain,
                    parent: parent,
                    leaf: leaf,
                    target: target,
                    hooks: hooks
                )
                let sibling = WriteStaging(chain: chain, fd: parent, anchor: location, isSeparate: false)
                do { return try performStagedWrite(source, dest, sibling) } catch is SiblingStagingRefused {
                    return runSeparateStaging(source, dest)
                }
            }
        } catch {
            return notCommitted(normalizedError(error), .none)
        }
    }

    private static func runSeparateStaging(_ source: WriteSource,
                                           _ dest: WriteDestination) -> WorkspaceFileWriteOutcome
    {
        do {
            return try withSeparateStaging(dest.location, dest.parent, dest.hooks) { try performStagedWrite(
                source,
                dest,
                $0
            ) }
        } catch {
            return notCommitted(normalizedError(error), .none)
        }
    }

    private static func performStagedWrite(
        _ source: WriteSource, _ dest: WriteDestination, _ staging: WriteStaging
    ) throws -> WorkspaceFileWriteOutcome {
        let prepared: PreparedWrite
        do {
            prepared = try prepareTemp(source, dest.target, staging, dest.hooks)
        } catch let refusal as SiblingStagingRefused {
            throw refusal
        } catch let err as TempPrepError {
            defer { Darwin.close(err.probe.fd) }
            let cleaner = ArtifactCleaner(chain: staging.chain, parent: staging.fd, hooks: dest.hooks)
            let state = cleaner.remove(
                .init(
                    name: err.name,
                    location: err.location,
                    expectedID: err.probe.expectedID,
                    borrowedFD: err.probe.fd
                ),
                unlinkCall: .cleanupTemporary
            )
            return postCleanupOutcome(err.reason, state, err.probe, dest)
        } catch {
            return notCommitted(normalizedError(error), .none)
        }
        defer { Darwin.close(prepared.fd) }

        let session = WriteSession(dest: dest, staging: staging, prepared: prepared)
        do {
            try session.validateNamespaces()
            dest.hooks.emit(.namespaceValidated)
            try validatePrepared(prepared, parent: staging.fd)
            switch dest.target {
            case let .existing(_, meta, _, _): try validateLeaf(dest.parent, dest.leaf, meta)
            case .missing: try validateMissing(dest.parent, dest.leaf)
            }
            try checkCancellation()
        } catch {
            return cleanupPreparedFailure(session, normalizedError(error))
        }
        return if case .existing = dest.target { commitExisting(session) } else { commitMissing(session) }
    }

    private static func openWriteTarget(
        _ parent: Int32, _ leaf: String, _ expectation: WorkspaceNoFollowFileWriteExpectation, _ source: WriteSource
    ) throws -> WriteTarget {
        switch expectation {
        case let .existing(id): return try openExisting(parent, leaf, expectedID: id, expectedContent: nil)
        case let .existingContent(id, digest):
            return try openExisting(
                parent,
                leaf,
                expectedID: id,
                expectedContent: source.originalContent(matching: digest)
            )
        case .missing:
            try validateMissing(parent, leaf)
            return .missing
        case .existingOrMissing:
            do {
                return try openExisting(parent, leaf, expectedID: nil, expectedContent: nil)
            } catch WorkspaceAnchoredFileSystemError.missing {
                return .missing
            }
        }
    }

    private static func openExisting(
        _ parent: Int32, _ leaf: String, expectedID: WorkspaceFileSystemIdentity?, expectedContent: OriginalContent?
    ) throws -> WriteTarget {
        try requireSingleComponent(leaf)
        let baseFlags = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        var raw = DarwinFS.openat(parent, leaf, flags: O_RDONLY | baseFlags)
        if raw < 0, expectedContent == nil, errno == EACCES || errno == EPERM {
            raw = DarwinFS.openat(parent, leaf, flags: O_EVTONLY | baseFlags)
        }
        guard let fd = OwnedFD(taking: raw) else { throw DarwinFS.openError(parentFD: parent, path: leaf, code: errno) }
        guard let st = DarwinFS.fstat(fd.rawValue) else { throw WorkspaceAnchoredFileSystemError.unreadable }
        guard DarwinFS.isRegularFile(st) else { throw WorkspaceAnchoredFileSystemError.notRegularFile }
        let meta = DarwinFS.metadata(from: st)
        try validateLeaf(parent, leaf, meta)
        if let expectedID, meta.identity != expectedID { throw WorkspaceAnchoredFileSystemError.changedIdentity }
        if let expectedContent {
            try validateFileContent(fd.rawValue, meta, exactMetadata: true) {
                try expectedContent.matches(descriptor: $0)
            }
            try validateLeaf(parent, leaf, meta)
        }
        return .existing(
            fd: fd.takeRawValue(),
            meta: meta,
            perms: mode_t(st.st_mode & 0o777),
            expected: expectedContent
        )
    }

    private static func prepareTemp(
        _ source: WriteSource, _ target: WriteTarget, _ staging: WriteStaging, _ hooks: Hooks
    ) throws -> PreparedWrite {
        let name = ".plainsong-write-\(UUID().uuidString).tmp"
        if !staging.isSeparate, hooks.injectedFailure?(.createSiblingTemporary) != nil { throw SiblingStagingRefused() }
        // Only new documents keep the mode assigned by the kernel after applying the umask.
        let replaces = if case .existing = target { true } else { false }
        let raw = DarwinFS.openat(
            staging.fd,
            name,
            flags: O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
            mode: replaces ? DarwinFS.replacementStagingMode : mode_t(0o666)
        )
        let err = errno
        guard raw >= 0 else {
            if !staging.isSeparate, err == EPERM || err == EACCES { throw SiblingStagingRefused() }
            throw writeFailure(errorNumber: err, otherwise: .unreadable)
        }
        guard let loc = staging.location(named: name) else {
            _ = DarwinFS.unlinkat(staging.fd, name)
            Darwin.close(raw)
            throw WorkspaceAnchoredFileSystemError
                .unreadable
        }
        if replaces { DarwinFS.prepareReplacementStaging(raw) }
        let expected = source.snapshot()
        return try populateTemp(raw, name, loc, target, expected, hooks)
    }

    // swiftlint:disable:next function_parameter_count
    private static func populateTemp(
        _ raw: Int32, _ name: String, _ loc: WorkspaceFileSystemLocation,
        _ target: WriteTarget, _ expected: (bytes: Data, digest: String), _ hooks: Hooks
    ) throws -> PreparedWrite {
        let count = Int64(expected.bytes.count)
        var createdID: WorkspaceFileSystemIdentity?
        do {
            let createdMeta = try regularFileMetadata(descriptor: raw)
            createdID = createdMeta.identity
            hooks.emit(.temporaryFileCreated)
            guard Darwin.ftruncate(raw, 0) == 0 else { throw writeFailure(errorNumber: errno, otherwise: .unreadable) }
            try DarwinFS.writeAllBytes(expected.bytes, descriptor: raw)
            if case let .existing(origFD, _, perms, _) = target {
                DarwinFS.copyPreservedMetadata(from: origFD, to: raw)
                guard Darwin.fchmod(raw, perms) == 0 else { throw writeFailure(
                    errorNumber: errno,
                    otherwise: .unreadable
                ) }
            }
            guard DarwinFS.syncDescriptor(raw) == 0 else { throw writeFailure(
                errorNumber: errno,
                otherwise: .durabilityFailed
            ) }
            let meta = try regularFileMetadata(descriptor: raw)
            guard meta.identity == createdMeta.identity else { throw WorkspaceAnchoredFileSystemError.changedIdentity }
            guard meta.byteCount == count else { throw WorkspaceAnchoredFileSystemError.changedContent }
            if try !fileContentsMatch(descriptor: raw, bytes: expected.bytes) {
                throw WorkspaceAnchoredFileSystemError.changedContent
            }
            try checkCancellation()
            hooks.emit(.temporaryFilePrepared)
            return PreparedWrite(
                fd: raw,
                name: name,
                location: loc,
                meta: meta,
                expectedBytes: expected.bytes,
                expectedDigest: expected.digest
            )
        } catch {
            let probe = RecoveryProbe(
                fd: raw,
                expectedID: createdID,
                expectedBytes: count,
                expectedDigest: expected.digest
            )
            throw TempPrepError(reason: normalizedError(error), name: name, location: loc, probe: probe)
        }
    }

    /// Runs `body` with a separate staging directory for `location`, then removes that
    /// directory when the write left it empty. A directory that still holds a reported
    /// artifact is kept so its outcome location stays valid.
    private static func withSeparateStaging<T>(
        _ location: WorkspaceFileSystemLocation, _ parentFD: Int32, _ hooks: Hooks, _ body: (WriteStaging) throws -> T
    ) throws -> T {
        let authority: WorkspaceFileSystemRootAuthority
        do {
            authority =
                try WorkspaceFileSystemRootAuthority(rootURL: hooks.itemReplacementDirectory(for: location.fileURL))
        } catch {
            throw WorkspaceAnchoredFileSystemError.writeNotPermitted
        }
        let parentID = try directoryDescriptorIdentity(parentFD)
        guard authority.physicalIdentity != parentID else { throw WorkspaceAnchoredFileSystemError.writeNotPermitted }
        defer {
            if let path = try? WorkspaceLiteralFileURL.absolutePath(of: authority.canonicalRootURL),
               let st = DarwinFS.fstatat(AT_FDCWD, path, flags: AT_SYMLINK_NOFOLLOW_ANY),
               DarwinFS.isDirectory(st), DarwinFS.identity(from: st) == authority.physicalIdentity
            { _ = DarwinFS.unlinkat(AT_FDCWD, path, flags: AT_REMOVEDIR | AT_SYMLINK_NOFOLLOW_ANY) }
        }
        guard authority.physicalIdentity.device == parentID.device
        else { throw WorkspaceAnchoredFileSystemError.writeNotPermitted }
        let anchor = try WorkspaceFileSystemLocation(rootAuthority: authority, relativePath: "staging")
        return try withAnchoredParent(at: anchor, hooks: .production) { chain, fd, _ in
            hooks.emit(.separateStagingAnchored)
            return try body(WriteStaging(chain: chain, fd: fd, anchor: anchor, isSeparate: true))
        }
    }
}
