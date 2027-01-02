import Darwin
import Foundation

/// Read-only access that gives the kernel the whole root-relative path in one call.
///
/// `withAnchoredParent` opens every folder on the way and proves the chain again around each
/// step, because a write has to publish through the exact parent it validated. A read publishes
/// nothing to the folder. It needs one proof, taken after the last byte: the root-relative path,
/// with no symlink in any component, still names the file that was opened, and the root spelling
/// still names the captured folder. A workspace search reads thousands of files, so the
/// difference is most of its run time.
extension WorkspaceAnchoredFileSystem {
    /// `read(_:maximumByteCount:hooks:)` for a caller that will not write to the same folder.
    static func readWholePath(
        _ location: WorkspaceFileSystemLocation,
        maximumByteCount: Int,
        hooks: Hooks = .production
    ) throws -> ReadResult {
        let (data, opened, proven) = try withRegularFileOpenedByPath(location, hooks: hooks) { descriptor in
            let data = try readAllBytes(
                descriptor: descriptor,
                maximumByteCount: maximumByteCount,
                hooks: hooks
            )
            hooks.emit(.bytesRead)
            return data
        }
        // The metadata covers the time from before the first byte to after the last one.
        guard opened == proven else { throw WorkspaceAnchoredFileSystemError.unstable }
        return ReadResult(data: data, metadata: proven)
    }

    /// `validate(_:hooks:)` for a caller that will not write to the same folder. The content may
    /// change meanwhile: only the file's identity matters, and the newest metadata is returned.
    static func validateWholePath(
        _ location: WorkspaceFileSystemLocation,
        hooks: Hooks = .production
    ) throws -> WorkspaceCoherentFileMetadata {
        try withRegularFileOpenedByPath(location, hooks: hooks) { _ in }.proven
    }

    /// Returns the metadata sampled when the file was opened and when its path was proven.
    private static func withRegularFileOpenedByPath<Value>(
        _ location: WorkspaceFileSystemLocation,
        hooks: Hooks,
        _ body: (Int32) throws -> Value
    ) throws -> (value: Value, opened: WorkspaceCoherentFileMetadata, proven: WorkspaceCoherentFileMetadata) {
        try checkCancellation()
        let root = location.rootAuthority
        let path = location.relativePath
        return try root.withRetainedRootDescriptor { rootDescriptor in
            hooks.emit(.rootAnchored)
            hooks.emit(.parentAnchored)
            let descriptor = path.withCStringPreservingErrno {
                Darwin.openat(rootDescriptor, $0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            }
            guard descriptor >= 0 else {
                // A second lookup with AT_SYMLINK_NOFOLLOW would follow intermediate links.
                // O_NOFOLLOW_ANY already reports a link anywhere on this path as ELOOP.
                let openError = errno
                hooks.afterWholePathOpenFailure?()
                // A replaced root explains the failure better than the file it no longer holds.
                try root.validateCanonicalSpelling()
                throw errorForOpenErrno(openError)
            }
            defer { Darwin.close(descriptor) }
            hooks.emit(.fileOpened)

            let opened = try regularFileMetadata(descriptor: descriptor)
            let value = try body(descriptor)
            hooks.emit(.postflight)
            let proven = try metadata(ofPath: path, rootDescriptor: rootDescriptor)
            guard proven.identity == opened.identity else {
                throw WorkspaceAnchoredFileSystemError.namespaceChanged
            }
            try root.validateCanonicalSpelling()
            hooks.emit(.namespaceValidated)
            try checkCancellation()
            return (value, opened, proven)
        }
    }

    private static func metadata(
        ofPath path: String,
        rootDescriptor: Int32
    ) throws -> WorkspaceCoherentFileMetadata {
        var status = stat()
        let result = path.withCStringPreservingErrno {
            Darwin.fstatat(rootDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW_ANY)
        }
        guard result == 0, WorkspaceCoherentFileReader.isRegularFile(status) else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        return WorkspaceCoherentFileReader.metadata(from: status)
    }
}

extension WorkspaceFileSystemRootAuthority {
    /// Proves in one call that the captured spelling, with no symlink in any component, still
    /// names the captured folder.
    func validateCanonicalSpelling() throws {
        try validateRootSpelling(canonicalRootURL)
    }

    private func validateRootSpelling(_ url: URL) throws {
        var status = stat()
        let result = try WorkspaceLiteralFileURL.absolutePath(of: url).withCStringPreservingErrno {
            Darwin.fstatat(AT_FDCWD, $0, &status, AT_SYMLINK_NOFOLLOW_ANY)
        }
        guard result == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              UInt64(UInt32(bitPattern: status.st_dev)) == physicalIdentity.device,
              UInt64(status.st_ino) == physicalIdentity.inode
        else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    /// Whether `relativePath` is already the exact spelling the kernel reports for a regular
    /// file under this root, reached without a symlink.
    ///
    /// `canonicalizedLocation` could then only return the same path, so a caller
    /// that is about to open the file can skip it. `false` says nothing about the file: ask
    /// `canonicalizedLocation` for the alias target or the exact error.
    ///
    /// The kernel's spelling starts at the root's current name, so a moved root also gives `false`.
    /// Whether another folder now covers that name is left to the proof after the read.
    ///
    /// This does not ask whether the file is readable. On macOS that permission check costs
    /// about ten times the lookup and does not run in parallel, and the open repeats it anyway.
    func isCanonicalRegularFile(relativePath: String) -> Bool {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_FULLPATH)
        return withUnsafeTemporaryAllocation(byteCount: Int(MAXPATHLEN) + 64, alignment: 8) { reply in
            let result = withRetainedRootDescriptor { rootDescriptor in
                relativePath.withCStringPreservingErrno {
                    Darwin.getattrlistat(
                        rootDescriptor, $0, &request, reply.baseAddress, reply.count, UInt(FSOPT_NOFOLLOW_ANY)
                    )
                }
            }
            guard result == 0,
                  let attributes = WholePathAttributes(reply: UnsafeRawBufferPointer(reply)),
                  attributes.isRegularFile,
                  let rootPath = try? WorkspaceLiteralFileURL.absolutePath(of: canonicalRootURL)
            else { return false }
            let prefix = rootPath.hasTrailingPathSeparator ? rootPath : rootPath + "/"
            return attributes.path.elementsEqual((prefix + relativePath).utf8)
        }
    }

    /// Whether the captured root spelling changed to an equivalent spelling on a
    /// case-insensitive volume while retaining the same physical root identity. Other moves
    /// and replacements remain namespace changes.
    func hasCaseInsensitiveCanonicalRename() -> Bool {
        caseRenamedSearchRootURL() != nil
    }

    /// Ask once per search, never once per candidate. Both spellings must still name
    /// the retained directory without crossing a link, including above the root.
    func caseRenamedSearchRootURL() -> URL? {
        do {
            let current = try withRetainedRootDescriptor { descriptor in
                try Self.descriptorURL(descriptor, isDirectory: true)
            }
            guard !WorkspaceLiteralFileURL.pathBytesMatch(current, canonicalRootURL),
                  try !withRetainedRootDescriptor(WorkspaceAnchoredFileSystem.directoryIsCaseSensitive)
            else { return nil }
            try validateCanonicalSpelling()
            try validateRootSpelling(current)
            return current
        } catch {
            return nil
        }
    }
}

/// The reply to `ATTR_CMN_OBJTYPE | ATTR_CMN_FULLPATH`: a total length, then each value in bit
/// order, with the path stored as an offset from its own reference.
private struct WholePathAttributes {
    let isRegularFile: Bool
    let path: Slice<UnsafeRawBufferPointer>

    init?(reply: UnsafeRawBufferPointer) {
        let typeOffset = 4, referenceOffset = 8
        let headerLength = referenceOffset + MemoryLayout<attrreference_t>.size
        let length = Int(reply.loadUnaligned(as: UInt32.self))
        guard length >= headerLength, length <= reply.count else { return nil }

        let type = reply.loadUnaligned(fromByteOffset: typeOffset, as: fsobj_type_t.self)
        isRegularFile = type == VREG.rawValue

        // The path is NUL-terminated and its length counts the NUL.
        let reference = reply.loadUnaligned(fromByteOffset: referenceOffset, as: attrreference_t.self)
        let start = referenceOffset + Int(reference.attr_dataoffset)
        let end = start + Int(reference.attr_length) - 1
        guard start >= headerLength, end > start, end < length, reply[end] == 0 else { return nil }
        path = reply[start ..< end]
    }
}
