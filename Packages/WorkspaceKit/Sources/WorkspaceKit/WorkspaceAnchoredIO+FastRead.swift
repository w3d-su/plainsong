import Darwin
import Foundation

final class WorkspaceAnchoredDirectoryChain {
    struct Directory {
        let descriptor: Int32
        let componentFromParent: String?
        let identity: WorkspaceFileSystemIdentity
    }

    private(set) var directories: [Directory]
    private let expectedRootIdentity: WorkspaceFileSystemIdentity
    private let rootBindingURL: URL

    init(directories: [Directory], expectedRootIdentity: WorkspaceFileSystemIdentity, rootBindingURL: URL) {
        self.directories = directories
        self.expectedRootIdentity = expectedRootIdentity
        self.rootBindingURL = rootBindingURL
    }

    deinit {
        for directory in directories.reversed() {
            Darwin.close(directory.descriptor)
        }
    }

    var parentDescriptor: Int32 {
        directories[directories.count - 1].descriptor
    }

    func append(component: String, descriptor: consuming OwnedFD) throws {
        let identity = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(descriptor.rawValue)
        let entry = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
            parentDescriptor: parentDescriptor, component: component
        )
        guard entry.isDirectory, entry.identity == identity else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        directories.append(Directory(
            descriptor: descriptor.takeRawValue(), componentFromParent: component, identity: identity
        ))
    }

    func validateNamespace() throws {
        do {
            try revalidateRootBinding()
            guard directories[0].identity == expectedRootIdentity else {
                throw WorkspaceAnchoredFileSystemError.namespaceChanged
            }
            for (index, dir) in directories.enumerated() {
                guard try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(dir.descriptor) == dir.identity
                else {
                    throw WorkspaceAnchoredFileSystemError.namespaceChanged
                }
                guard index > 0, let component = dir.componentFromParent else { continue }
                let entry = try WorkspaceAnchoredFileSystem.directoryEntryIdentity(
                    parentDescriptor: directories[index - 1].descriptor, component: component
                )
                guard entry.isDirectory, entry.identity == dir.identity else {
                    throw WorkspaceAnchoredFileSystemError.namespaceChanged
                }
            }
        } catch WorkspaceAnchoredFileSystemError.cancelled {
            throw WorkspaceAnchoredFileSystemError.cancelled
        } catch {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    private func revalidateRootBinding() throws {
        let path = try WorkspaceLiteralFileURL.absolutePath(of: rootBindingURL)
        let raw = path.withCStringPreservingErrno { Darwin.open($0, O_SEARCH | O_CLOEXEC | O_NOFOLLOW) }
        guard let fd = OwnedFD(taking: raw) else {
            let code = errno
            if code == ENOENT || code == ENOTDIR || code == ELOOP {
                throw WorkspaceAnchoredFileSystemError.namespaceChanged
            }
            return
        }
        let identity = try WorkspaceAnchoredFileSystem.directoryDescriptorIdentity(fd.rawValue)
        guard identity == expectedRootIdentity else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
    }
}

extension WorkspaceAnchoredFileSystem {
    /// 3-syscall read-only anchored open using Darwin's kernel-atomic `O_NOFOLLOW_ANY`.
    static func fastReadOnly(
        rootAuthority: WorkspaceFileSystemRootAuthority,
        relativePath: String,
        maximumByteCount: Int?
    ) throws -> ReadResult {
        try checkCancellation()
        let fd = try openReadOnlyNoFollowAny(rootAuthority: rootAuthority, relativePath: relativePath)
        let before = try regularFileMetadata(descriptor: fd.rawValue)
        let data = try DarwinFS.readAllBytes(
            descriptor: fd.rawValue,
            maximumByteCount: maximumByteCount,
            hintCapacity: Int(before.byteCount)
        )
        let after = try regularFileMetadata(descriptor: fd.rawValue)
        guard before == after else { throw WorkspaceAnchoredFileSystemError.unstable }
        if maximumByteCount == nil, after.byteCount != Int64(data.count) {
            throw WorkspaceAnchoredFileSystemError.unstable
        }
        return ReadResult(data: data, metadata: after)
    }

    static func fastValidateReadOnly(
        rootAuthority: WorkspaceFileSystemRootAuthority,
        relativePath: String
    ) throws -> WorkspaceCoherentFileMetadata {
        try checkCancellation()
        let fd = try openReadOnlyNoFollowAny(rootAuthority: rootAuthority, relativePath: relativePath)
        return try regularFileMetadata(descriptor: fd.rawValue)
    }

    private static func openReadOnlyNoFollowAny(
        rootAuthority: WorkspaceFileSystemRootAuthority,
        relativePath: String
    ) throws -> OwnedFD {
        try rootAuthority.withRetainedRootDescriptor { rootFD in
            let raw = relativePath.withCStringPreservingErrno {
                Darwin.openat(rootFD, $0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            }
            guard let fd = OwnedFD(taking: raw) else {
                let code = errno
                var status = stat()
                let statResult = relativePath.withCStringPreservingErrno {
                    Darwin.fstatat(rootFD, $0, &status, AT_SYMLINK_NOFOLLOW)
                }
                if statResult == 0, (status.st_mode & S_IFMT) == S_IFLNK {
                    throw WorkspaceAnchoredFileSystemError.symbolicLink
                }
                throw switch code {
                case ENOENT, ENOTDIR: WorkspaceAnchoredFileSystemError.missing
                case ELOOP: WorkspaceAnchoredFileSystemError.symbolicLink
                default: WorkspaceAnchoredFileSystemError.unreadable
                }
            }
            return fd
        }
    }
}
