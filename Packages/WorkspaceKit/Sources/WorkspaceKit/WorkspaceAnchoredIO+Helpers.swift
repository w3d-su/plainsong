import Darwin
import Foundation

extension WorkspaceAnchoredFileSystem {
    static func directoryDescriptorIdentity(_ descriptor: Int32) throws -> WorkspaceFileSystemIdentity {
        var status = stat()
        guard Darwin.fstat(descriptor, &status) == 0 else { throw WorkspaceAnchoredFileSystemError.unreadable }
        guard (status.st_mode & S_IFMT) == S_IFDIR else { throw WorkspaceAnchoredFileSystemError.notRegularFile }
        return DarwinFS.identity(from: status)
    }

    static func validateDirectoryMutationExpectation(
        parentDescriptor: Int32,
        expectation: WorkspaceItemMutationExpectation
    ) throws {
        guard expectation.kind == .directory,
              try directoryDescriptorIdentity(parentDescriptor) == expectation.identity
        else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
    }

    static func regularFileMetadata(descriptor: Int32) throws -> WorkspaceCoherentFileMetadata {
        var status = stat()
        guard Darwin.fstat(descriptor, &status) == 0 else { throw WorkspaceAnchoredFileSystemError.unreadable }
        guard DarwinFS.isRegularFile(status) else { throw WorkspaceAnchoredFileSystemError.notRegularFile }
        return DarwinFS.metadata(from: status)
    }

    static func directoryEntryIdentity(parentDescriptor: Int32, component: String) throws -> DirectoryEntryIdentity {
        try requireSingleComponent(component)
        var status = stat()
        let result = component.withCStringPreservingErrno {
            Darwin.fstatat(parentDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW)
        }
        guard result == 0 else {
            throw errno == ENOENT ? WorkspaceAnchoredFileSystemError.missing : WorkspaceAnchoredFileSystemError
                .unreadable
        }
        return DirectoryEntryIdentity(identity: DarwinFS.identity(from: status), fileType: status.st_mode & S_IFMT)
    }

    static func validateNameStillReferencesDescriptor(
        parentDescriptor: Int32,
        leaf: String,
        metadata: WorkspaceCoherentFileMetadata
    ) throws {
        let entry: DirectoryEntryIdentity
        do {
            entry = try directoryEntryIdentity(parentDescriptor: parentDescriptor, component: leaf)
        } catch WorkspaceAnchoredFileSystemError.missing {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        guard entry.isRegularFile, entry.identity == metadata.identity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    static func validateNameStillReferencesEntry(
        parentDescriptor: Int32,
        leaf: String,
        entry: DirectoryEntryIdentity
    ) throws {
        guard try directoryEntryIdentity(parentDescriptor: parentDescriptor, component: leaf) == entry else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    static func validateMissingName(parentDescriptor: Int32, leaf: String) throws {
        do {
            _ = try directoryEntryIdentity(parentDescriptor: parentDescriptor, component: leaf)
            throw WorkspaceAnchoredFileSystemError.changedIdentity
        } catch WorkspaceAnchoredFileSystemError.missing {
            return
        }
    }

    static func requireSingleComponent(_ component: String) throws {
        guard !component.isEmpty, !component.containsPathSeparator, !component.utf8.contains(0) else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    static func openDirectory(parentDescriptor: Int32, component: String) throws -> OwnedFD {
        try requireSingleComponent(component)
        let raw = component.withCStringPreservingErrno {
            Darwin.openat(parentDescriptor, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard let fd = OwnedFD(taking: raw) else {
            throw errorForFailedOpen(parentDescriptor: parentDescriptor, component: component)
        }
        return fd
    }

    static func openFile(parentDescriptor: Int32, leaf: String, flags: Int32) throws -> OwnedFD {
        try requireSingleComponent(leaf)
        let raw = leaf.withCStringPreservingErrno { Darwin.openat(parentDescriptor, $0, flags) }
        guard let fd = OwnedFD(taking: raw) else {
            throw errorForFailedOpen(parentDescriptor: parentDescriptor, component: leaf)
        }
        return fd
    }

    static func errorForFailedOpen(parentDescriptor: Int32, component: String) -> WorkspaceAnchoredFileSystemError {
        let openError = errno
        var status = stat()
        let result = component.withCStringPreservingErrno {
            Darwin.fstatat(parentDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW)
        }
        if result == 0, (status.st_mode & S_IFMT) == S_IFLNK { return .symbolicLink }
        return switch openError {
        case ENOENT, ENOTDIR: .missing
        case ELOOP: .symbolicLink
        default: .unreadable
        }
    }

    static func directoryIsCaseSensitive(_ descriptor: Int32) throws -> Bool {
        errno = 0
        let value = Darwin.fpathconf(descriptor, _PC_CASE_SENSITIVE)
        guard value >= 0 else { throw WorkspaceAnchoredFileSystemError.unreadable }
        return value != 0
    }

    static func storedEntryName(parentDescriptor: Int32, leaf: String) throws -> [UInt8]? {
        try DarwinFS.storedEntryName(parentDescriptor: parentDescriptor, leaf: leaf)
    }

    static func volumeWriteCapabilities(descriptor: Int32) -> VolumeWriteCapabilities? {
        DarwinFS.volumeWriteCapabilities(descriptor: descriptor)
    }

    static func volumeRefusal(
        for target: WriteTarget,
        parentDescriptor: Int32,
        hooks: Hooks
    ) -> WorkspaceAnchoredFileSystemError? {
        guard let capabilities = hooks.volumeWriteCapabilities(descriptor: parentDescriptor) else {
            return .unsupportedVolume
        }
        if capabilities.isReadOnly { return .readOnlyVolume }
        if !capabilities.exclusiveRename { return .unsupportedVolume }
        if case .existing = target, !capabilities.swapRename { return .unsupportedVolume }
        return nil
    }

    static func writeFailure(
        errorNumber: Int32,
        otherwise fallback: WorkspaceAnchoredFileSystemError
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
        try DarwinFS.writeAllBytes(data, descriptor: descriptor)
    }

    static func sha256Digest(_ data: Data) -> String {
        SHA256Hex.digest(of: data)
    }

    static func sha256Digest(descriptor: Int32) throws -> String {
        try SHA256Hex.digest(descriptor: descriptor)
    }

    static func fileContentsMatch(descriptor: Int32, bytes: Data) throws -> Bool {
        try bytes.withUnsafeBytes { try DarwinFS.fileContentsMatch(descriptor: descriptor, expected: $0) }
    }

    static func fileContentsMatch(descriptor: Int32, expected: UnsafeRawBufferPointer) throws -> Bool {
        try DarwinFS.fileContentsMatch(descriptor: descriptor, expected: expected)
    }

    static func checkCancellation() throws {
        if !ignoresInheritedTaskCancellation, Task.isCancelled {
            throw WorkspaceAnchoredFileSystemError.cancelled
        }
    }

    static func normalizedError(_ error: Error) -> WorkspaceAnchoredFileSystemError {
        error as? WorkspaceAnchoredFileSystemError ?? .unreadable
    }

    /// O(1) literal-spelling lookup using `ATTR_CMN_NAME`, working on both listed and `O_SEARCH` parents.
    static func exactDirectoryEntry(parentDescriptor: Int32, leaf: String) throws -> DirectoryEntryIdentity? {
        guard leaf != ".", leaf != ".." else { return nil }
        guard let storedBefore = try storedEntryName(parentDescriptor: parentDescriptor, leaf: leaf),
              storedBefore.elementsEqual(leaf.utf8)
        else { return nil }
        let entry: DirectoryEntryIdentity
        do {
            entry = try directoryEntryIdentity(parentDescriptor: parentDescriptor, component: leaf)
        } catch WorkspaceAnchoredFileSystemError.missing {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        guard let storedAfter = try storedEntryName(parentDescriptor: parentDescriptor, leaf: leaf),
              storedAfter.elementsEqual(leaf.utf8)
        else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        return entry
    }

    private struct TargetInspectionContext {
        let location: WorkspaceFileSystemLocation
        let chain: DirectoryDescriptorChain
        let parent: Int32
        let leaf: String
        let canonicalParentURL: URL
        let isCaseSensitive: Bool
        let hooks: Hooks
    }

    /// Inspects the writer's exact target namespace in O(1) without directory listing, supporting
    /// `O_SEARCH` single-file Powerbox grants and avoiding locale-sensitive comparisons.
    static func inspectFileTarget(
        _ location: WorkspaceFileSystemLocation,
        hooks: Hooks = .production
    ) throws -> WorkspaceNoFollowFileTargetInspection {
        try withAnchoredParent(at: location, hooks: hooks) { chain, parent, leaf in
            try checkCancellation()
            let context = try TargetInspectionContext(
                location: location,
                chain: chain,
                parent: parent,
                leaf: leaf,
                canonicalParentURL: WorkspaceFileSystemRootAuthority.descriptorURL(parent, isDirectory: true),
                isCaseSensitive: directoryIsCaseSensitive(parent),
                hooks: hooks
            )
            let entry: DirectoryEntryIdentity
            do {
                entry = try directoryEntryIdentity(parentDescriptor: parent, component: leaf)
            } catch WorkspaceAnchoredFileSystemError.missing {
                return try inspectMissingFileTarget(context)
            }
            return try inspectExistingFileTarget(context, entry: entry)
        }
    }

    private static func inspectMissingFileTarget(
        _ context: TargetInspectionContext
    ) throws -> WorkspaceNoFollowFileTargetInspection {
        try context.chain.validateNamespace()
        context.hooks.emit(.namespaceValidated)
        try validateMissingName(parentDescriptor: context.parent, leaf: context.leaf)
        context.hooks.emit(.postflight)
        try checkCancellation()
        try validateMissingName(parentDescriptor: context.parent, leaf: context.leaf)
        try context.chain.validateNamespace()
        let finalParentURL = try revalidatedParentURL(context.parent, expected: context.canonicalParentURL)
        let relPath = try context.location.rootAuthority.relativePath(
            forCanonicalDescriptorParentURL: finalParentURL, leaf: context.leaf
        )
        return try WorkspaceNoFollowFileTargetInspection(
            state: .missing,
            canonicalLocation: context.location.rootAuthority.location(relativePath: relPath),
            parentIsCaseSensitive: context.isCaseSensitive
        )
    }

    private static func inspectExistingFileTarget(
        _ context: TargetInspectionContext,
        entry: DirectoryEntryIdentity
    ) throws -> WorkspaceNoFollowFileTargetInspection {
        guard entry.isRegularFile else {
            throw entry.fileType == S_IFLNK
                ? WorkspaceAnchoredFileSystemError.symbolicLink
                : WorkspaceAnchoredFileSystemError.notRegularFile
        }
        let canonicalLeaf = try canonicalLeafName(
            parentDescriptor: context.parent, requestedLeaf: context.leaf, expected: entry
        )
        context.hooks.emit(.fileOpened)
        try context.chain.validateNamespace()
        context.hooks.emit(.namespaceValidated)
        try validateNameStillReferencesEntry(parentDescriptor: context.parent, leaf: context.leaf, entry: entry)
        try validateNameStillReferencesEntry(parentDescriptor: context.parent, leaf: canonicalLeaf, entry: entry)
        context.hooks.emit(.postflight)
        try checkCancellation()
        let finalEntry = try existingDirectoryEntry(parentDescriptor: context.parent, leaf: context.leaf)
        guard finalEntry == entry else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
        let finalLeaf = try canonicalLeafName(
            parentDescriptor: context.parent, requestedLeaf: context.leaf, expected: finalEntry
        )
        guard finalLeaf.utf8.elementsEqual(canonicalLeaf.utf8) else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        try context.chain.validateNamespace()
        try validateNameStillReferencesEntry(parentDescriptor: context.parent, leaf: context.leaf, entry: finalEntry)
        try validateNameStillReferencesEntry(parentDescriptor: context.parent, leaf: finalLeaf, entry: finalEntry)
        let finalParentURL = try revalidatedParentURL(context.parent, expected: context.canonicalParentURL)
        let relPath = try context.location.rootAuthority.relativePath(
            forCanonicalDescriptorParentURL: finalParentURL, leaf: finalLeaf
        )
        return try WorkspaceNoFollowFileTargetInspection(
            state: .regular(finalEntry.identity),
            canonicalLocation: context.location.rootAuthority.location(relativePath: relPath),
            parentIsCaseSensitive: context.isCaseSensitive
        )
    }

    private static func revalidatedParentURL(_ parent: Int32, expected: URL) throws -> URL {
        let finalURL = try WorkspaceFileSystemRootAuthority.descriptorURL(parent, isDirectory: true)
        guard WorkspaceLiteralFileURL.pathBytesMatch(finalURL, expected) else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        return finalURL
    }

    private static func existingDirectoryEntry(parentDescriptor: Int32, leaf: String) throws -> DirectoryEntryIdentity {
        do {
            return try directoryEntryIdentity(parentDescriptor: parentDescriptor, component: leaf)
        } catch WorkspaceAnchoredFileSystemError.missing {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    private static func canonicalLeafName(
        parentDescriptor: Int32,
        requestedLeaf: String,
        expected: DirectoryEntryIdentity
    ) throws -> String {
        guard let storedBytes = try storedEntryName(parentDescriptor: parentDescriptor, leaf: requestedLeaf),
              let canonical = String(bytes: storedBytes, encoding: .utf8),
              !canonical.isEmpty,
              canonical != ".", canonical != ".."
        else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        guard try existingDirectoryEntry(parentDescriptor: parentDescriptor, leaf: canonical) == expected else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        return canonical
    }
}
