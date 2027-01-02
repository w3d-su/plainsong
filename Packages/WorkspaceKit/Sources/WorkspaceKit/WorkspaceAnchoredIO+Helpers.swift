import Darwin
import Foundation

extension WorkspaceAnchoredFileSystem {
    static func directoryDescriptorIdentity(_ fd: Int32) throws -> WorkspaceFileSystemIdentity {
        guard let st = DarwinFS.fstat(fd) else { throw WorkspaceAnchoredFileSystemError.unreadable }
        guard DarwinFS.isDirectory(st) else { throw WorkspaceAnchoredFileSystemError.notRegularFile }
        return DarwinFS.identity(from: st)
    }

    static func validateDirectoryExpectation(_ parent: Int32, _ exp: WorkspaceItemMutationExpectation) throws {
        guard exp.kind == .directory, try directoryDescriptorIdentity(parent) == exp.identity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    static func regularFileMetadata(descriptor fd: Int32) throws -> WorkspaceCoherentFileMetadata {
        guard let st = DarwinFS.fstat(fd) else { throw WorkspaceAnchoredFileSystemError.unreadable }
        guard DarwinFS.isRegularFile(st) else { throw WorkspaceAnchoredFileSystemError.notRegularFile }
        return DarwinFS.metadata(from: st)
    }

    static func entryIdentity(_ parent: Int32, _ component: String) throws -> DirectoryEntryIdentity {
        try requireSingleComponent(component)
        guard let st = DarwinFS.fstatat(parent, component, flags: AT_SYMLINK_NOFOLLOW) else {
            throw errno == ENOENT
                ? WorkspaceAnchoredFileSystemError.missing
                : WorkspaceAnchoredFileSystemError.unreadable
        }
        return DirectoryEntryIdentity(identity: DarwinFS.identity(from: st), fileType: st.st_mode & S_IFMT)
    }

    static func existingEntry(_ parent: Int32, _ leaf: String) throws -> DirectoryEntryIdentity {
        do { return try entryIdentity(parent, leaf) } catch WorkspaceAnchoredFileSystemError.missing {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    static func validateLeaf(_ parent: Int32, _ leaf: String, _ meta: WorkspaceCoherentFileMetadata) throws {
        let entry = try existingEntry(parent, leaf)
        guard entry.isRegularFile, entry.identity == meta.identity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    static func validateEntry(_ parent: Int32, _ leaf: String, _ entry: DirectoryEntryIdentity) throws {
        guard try entryIdentity(parent, leaf) == entry else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
    }

    static func validateMissing(_ parent: Int32, _ leaf: String) throws {
        do {
            _ = try entryIdentity(parent, leaf)
            throw WorkspaceAnchoredFileSystemError.changedIdentity
        } catch WorkspaceAnchoredFileSystemError.missing {
            return
        }
    }

    /// `openat` and `fstatat` resolve every `0x2F` byte in the name, and a leading one discards
    /// the parent descriptor. A name that is not one component would leave the anchored walk.
    static func requireSingleComponent(_ component: String) throws {
        guard !component.isEmpty, !component.containsPathSeparator, !component.utf8.contains(0) else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    static func openFile(parentDescriptor: Int32, leaf: String, flags: Int32) throws -> OwnedFD {
        try requireSingleComponent(leaf)
        guard let fd = OwnedFD(taking: DarwinFS.openat(parentDescriptor, leaf, flags: flags)) else {
            throw DarwinFS.openError(parentFD: parentDescriptor, path: leaf, code: errno)
        }
        return fd
    }

    static func directoryIsCaseSensitive(_ fd: Int32) throws -> Bool {
        errno = 0
        let val = Darwin.fpathconf(fd, _PC_CASE_SENSITIVE)
        guard val >= 0 else { throw WorkspaceAnchoredFileSystemError.unreadable }
        return val != 0
    }

    /// The spelling a listing of the parent gives for the entry `leaf` reaches, or nil without one.
    ///
    /// On APFS the name attribute is that spelling. ExFAT composes the attribute but lists decomposed
    /// names, and other volumes are unmeasured, so their parents are listed. A parent that refuses
    /// listing but permits lookup (`~/.Trash` in the sandbox) is always answered from the attribute.
    static func storedEntryName(
        parentDescriptor parent: Int32, leaf: String, listsParent: Bool? = nil
    ) throws -> [UInt8]? {
        guard listsParent ?? !DarwinFS.isAPFS(parent), let names = try listedNames(parent, equivalentTo: leaf)
        else { return try DarwinFS.storedEntryName(parentDescriptor: parent, leaf: leaf) }
        if names.contains(where: { $0.utf8.elementsEqual(leaf.utf8) }) { return Array(leaf.utf8) }
        guard !names.isEmpty else { return nil }
        let target: DirectoryEntryIdentity
        do { target = try entryIdentity(parent, leaf) } catch WorkspaceAnchoredFileSystemError.missing { return nil }
        let matches = try names.filter { try existingEntry(parent, $0) == target }
        return matches.count == 1 ? Array(matches[0].utf8) : nil
    }

    private static func listedNames(_ parent: Int32, equivalentTo leaf: String) throws -> [String]? {
        guard let fd = OwnedFD(taking: DarwinFS.openat(
            parent, ".", flags: O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        )) else {
            if errno == EACCES || errno == EPERM { return nil }
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        var names: [String] = []
        do {
            try DarwinFS.directoryEntries(fd.rawValue) { name in
                if name.compare(leaf, options: [.caseInsensitive]) == .orderedSame { names.append(name) }
                return (try? checkCancellation()) != nil
            }
        } catch { throw WorkspaceAnchoredFileSystemError.unreadable }
        try checkCancellation()
        return names
    }

    /// Reads the capabilities through an open descriptor on the volume (`fstatfs` and
    /// `fgetattrlist`), so no path is resolved. `nil` when either call fails or the reply is short.
    static func volumeWriteCapabilities(descriptor: Int32) -> VolumeWriteCapabilities? {
        DarwinFS.volumeWriteCapabilities(descriptor: descriptor)
    }

    /// The reason to refuse a write before anything is staged, or `nil` when the destination
    /// volume can carry the transaction. Every write needs `RENAME_EXCL`: it publishes a missing
    /// leaf and moves an artifact to its cleanup name. Replacing an existing leaf also needs
    /// `RENAME_SWAP`. A volume that does not answer is refused like one that answers no.
    ///
    /// Measured on macOS 27 disk images and recorded in
    /// `docs/decisions/2026-11-06-refuse-saves-on-volumes-without-atomic-rename.md`: exFAT and
    /// FAT32 advertise neither rename, and Mac OS Extended advertises no swap. Neither syscall
    /// result can stand in for the bits. FAT32 returns success for `RENAME_SWAP` after replacing
    /// the leaf like a plain rename, so the original is no longer rollback material. exFAT and
    /// FAT32 also renumber an empty file's inode on its first write, so a writer that got as far
    /// as staging fails its own identity check and leaves the temporary file behind.
    static func volumeRefusal(for target: WriteTarget, parent: Int32,
                              hooks: Hooks) -> WorkspaceAnchoredFileSystemError?
    {
        guard let caps = hooks.volumeWriteCapabilities(descriptor: parent) else { return .unsupportedVolume }
        if caps.isReadOnly { return .readOnlyVolume }
        if !caps.exclusiveRename { return .unsupportedVolume }
        if case .existing = target, !caps.swapRename { return .unsupportedVolume }
        return nil
    }

    /// The reason for a failed write-path call: the temporary file's create, truncate, write,
    /// `fsync` or `fchmod`, or a commit rename. A code without a reason of its own keeps the
    /// reason that call reported before (`fallback`).
    static func writeFailure(
        errorNumber: Int32, otherwise fallback: WorkspaceAnchoredFileSystemError
    ) -> WorkspaceAnchoredFileSystemError {
        switch errorNumber {
        case ENOTSUP: .unsupportedVolume
        case ENOSPC, EDQUOT: .insufficientSpace
        case EROFS: .readOnlyVolume
        case EPERM, EACCES: .writeNotPermitted
        default: fallback
        }
    }

    static func isPreservedExtendedAttribute(_ name: String) -> Bool {
        DarwinFS.isPreservedExtendedAttribute(name)
    }

    static func writeAllBytes(_ data: Data, descriptor: Int32) throws {
        try DarwinFS.writeAllBytes(
            data,
            descriptor: descriptor
        )
    }

    static func sha256Digest(_ data: Data) -> String {
        SHA256Hex.digest(of: data)
    }

    static func sha256Digest(descriptor: Int32) throws -> String {
        try SHA256Hex.digest(descriptor: descriptor)
    }

    static func checkCancellation() throws {
        if !ignoresInheritedTaskCancellation, Task.isCancelled { throw WorkspaceAnchoredFileSystemError.cancelled }
    }

    static func normalizedError(_ error: Error) -> WorkspaceAnchoredFileSystemError {
        error as? WorkspaceAnchoredFileSystemError ?? .unreadable
    }

    static func syncDirectory(_ fd: Int32) throws {
        guard DarwinFS.syncDescriptor(fd) == 0 else { throw WorkspaceAnchoredFileSystemError.durabilityFailed }
    }

    static func fileContentsMatch(descriptor: Int32, bytes: Data) throws -> Bool {
        try bytes.withUnsafeBytes { try DarwinFS.fileContentsMatch(descriptor: descriptor, expected: $0) }
    }

    static func fileContentsMatch(descriptor: Int32, expected: UnsafeRawBufferPointer) throws -> Bool {
        try DarwinFS.fileContentsMatch(descriptor: descriptor, expected: expected)
    }

    /// Returns only an entry whose directory spelling is byte-for-byte equal to `leaf`.
    /// `fstatat` alone is insufficient on case/normalization-insensitive filesystems because
    /// an equivalent spelling can resolve to the same inode even when that literal name is absent.
    ///
    /// On APFS, and for a parent that permits lookup but refuses listing (`EACCES`/`EPERM`:
    /// `~/.Trash` in the sandbox, a single-file grant's parent), the answer comes from the stored
    /// name of the entry the lookup reaches. That name is read on both sides of the identity lookup, so a case-only
    /// rename between them cannot pass off an equivalent entry as the literal one.
    static func exactDirectoryEntry(parentDescriptor: Int32, leaf: String) throws -> DirectoryEntryIdentity? {
        guard leaf != ".", leaf != "..",
              let before = try storedEntryName(parentDescriptor: parentDescriptor, leaf: leaf),
              before.elementsEqual(leaf.utf8)
        else { return nil }
        let entry = try existingEntry(parentDescriptor, leaf)
        guard let after = try storedEntryName(parentDescriptor: parentDescriptor, leaf: leaf),
              after.elementsEqual(leaf.utf8)
        else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
        return entry
    }

    /// Inspects the writer's exact target namespace without requiring content read permission.
    /// Existing leaves are sampled from the anchored parent entry; missing leaves retain the
    /// descriptor-derived parent spelling. The result is safe to compare with App session state.
    static func inspectFileTarget(
        _ loc: WorkspaceFileSystemLocation, hooks: Hooks = .production
    ) throws -> WorkspaceNoFollowFileTargetInspection {
        try withAnchoredParent(at: loc, hooks: hooks) { chain, parent, leaf in
            try checkCancellation()
            let expectedParentURL = try WorkspaceFileSystemRootAuthority.descriptorURL(parent, isDirectory: true)
            let isCaseSensitive = try directoryIsCaseSensitive(parent)
            let (state, finalLeaf) = try inspectTargetEntry(chain, parent, leaf, hooks)
            let finalParentURL = try WorkspaceFileSystemRootAuthority.descriptorURL(parent, isDirectory: true)
            guard WorkspaceLiteralFileURL.pathBytesMatch(finalParentURL, expectedParentURL) else {
                throw WorkspaceAnchoredFileSystemError.namespaceChanged
            }
            let rel = try loc.rootAuthority.relativePath(
                forCanonicalDescriptorParentURL: finalParentURL,
                leaf: finalLeaf
            )
            return try WorkspaceNoFollowFileTargetInspection(
                state: state, canonicalLocation: loc.rootAuthority.location(relativePath: rel),
                parentIsCaseSensitive: isCaseSensitive
            )
        }
    }

    private static func inspectTargetEntry(
        _ chain: DirectoryDescriptorChain, _ parent: Int32, _ leaf: String, _ hooks: Hooks
    ) throws -> (WorkspaceNoFollowFileTargetState, String) {
        let entry: DirectoryEntryIdentity
        do { entry = try entryIdentity(parent, leaf) } catch WorkspaceAnchoredFileSystemError.missing {
            try chain.validateNamespace()
            hooks.emit(.namespaceValidated)
            try validateMissing(parent, leaf)
            hooks.emit(.postflight)
            try checkCancellation()
            try validateMissing(parent, leaf)
            try chain.validateNamespace()
            return (.missing, leaf)
        }
        guard entry.isRegularFile else {
            throw entry.fileType == S_IFLNK
                ? WorkspaceAnchoredFileSystemError.symbolicLink : WorkspaceAnchoredFileSystemError.notRegularFile
        }
        let canonical = try canonicalLeafName(parent, leaf, expected: entry)
        hooks.emit(.fileOpened)
        try chain.validateNamespace()
        hooks.emit(.namespaceValidated)
        try validateEntry(parent, leaf, entry)
        try validateEntry(parent, canonical, entry)
        hooks.emit(.postflight)
        try checkCancellation()
        let finalEntry = try existingEntry(parent, leaf)
        guard finalEntry == entry else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
        let rechecked = try canonicalLeafName(parent, leaf, expected: finalEntry)
        guard rechecked.utf8.elementsEqual(canonical.utf8)
        else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
        try chain.validateNamespace()
        try validateEntry(parent, leaf, finalEntry)
        try validateEntry(parent, rechecked, finalEntry)
        return (.regular(finalEntry.identity), rechecked)
    }

    private static func canonicalLeafName(_ parent: Int32, _ req: String,
                                          expected: DirectoryEntryIdentity) throws -> String
    {
        guard let bytes = try storedEntryName(parentDescriptor: parent, leaf: req),
              let name = DarwinFS.entryName(bytes),
              !name.isEmpty, name != ".", name != "..", try existingEntry(parent, name) == expected
        else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
        return name
    }
}
