import Darwin
import Foundation

final class WorkspaceDirectoryCloneSource {
    let descriptor: Int32
    let policy: WorkspaceDirectoryClonePolicy
    let reportedPath: Data

    init(descriptor: Int32, policy: WorkspaceDirectoryClonePolicy, reportedPath: Data) {
        self.descriptor = descriptor; self.policy = policy; self.reportedPath = reportedPath
    }

    deinit { Darwin.close(descriptor) }
}

final class WorkspaceDirectoryCloneSourceRegistry: @unchecked Sendable {
    static let shared = WorkspaceDirectoryCloneSourceRegistry()
    private let lock = NSLock()
    private var sourcesByDevice: [UInt64: WorkspaceDirectoryCloneSource] = [:]

    func withSource<T>(
        for device: UInt64,
        create: () throws -> WorkspaceDirectoryCloneSource,
        validate: (WorkspaceDirectoryCloneSource) throws -> Void,
        body: (WorkspaceDirectoryCloneSource) throws -> T
    ) throws -> T {
        try lock.withLock {
            var source = sourcesByDevice[device]
            if let current = source {
                do { try validate(current) } catch { sourcesByDevice[device] = nil; source = nil }
            }
            if source == nil {
                let created = try create()
                try validate(created)
                sourcesByDevice[device] = created
                source = created
            }
            guard let source else { throw WorkspaceItemMutationFailure.unreadable }
            return try body(source)
        }
    }

    func resetForTesting() {
        lock.withLock { sourcesByDevice.removeAll() }
    }
}

enum WorkspaceDirectoryExtendedAttributeValue: Equatable { case readable(Data), accessControlled }

struct WorkspaceDirectoryClonePolicy: Equatable {
    let changeSeconds: Int64
    let changeNanoseconds: Int64
    let extendedAttributes: [String: WorkspaceDirectoryExtendedAttributeValue]
}

struct WorkspaceDirectoryCloneResult { let sourceRemainedExact: Bool }

enum WorkspaceDirectoryCloneSourceSupport {
    private static let allowedXattrs: Set<String> = ["com.apple.macl", "com.apple.provenance", "com.apple.quarantine"]

    private struct Snapshot: Equatable {
        let identity: WorkspaceFileSystemIdentity
        let mode: mode_t
        let owner: uid_t
        let group: gid_t
        let flags: UInt32
        let policy: WorkspaceDirectoryClonePolicy
        let reportedPath: Data

        func matchesIdentityAndAttributes(_ other: Snapshot) -> Bool {
            identity == other.identity && mode == other.mode && owner == other.owner
                && group == other.group && flags == other.flags
                && policy.extendedAttributes == other.policy.extendedAttributes
                && reportedPath == other.reportedPath
        }
    }

    static func makeUnlinkedSource(
        appropriateFor destination: WorkspaceFileSystemLocation, hooks: WorkspaceItemCreationHooks
    ) throws -> WorkspaceDirectoryCloneSource {
        let createdURL = try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination.rootURL, create: true
        )
        let createdPath = try WorkspaceLiteralFileURL.absolutePath(of: createdURL)
        guard let fd = OwnedFD(taking: DarwinFS.openat(
            AT_FDCWD,
            createdPath,
            flags: O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        ))
        else { throw WorkspaceItemMutationFailure.unreadable }

        let named = try captureSnapshot(descriptor: fd.rawValue, requiresNamedLink: true, includePath: true)
        func validateNamed() throws {
            guard let checkFD = OwnedFD(taking: DarwinFS.openat(
                      AT_FDCWD,
                      createdPath,
                      flags: O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
                  )),
                  try captureSnapshot(descriptor: checkFD.rawValue, requiresNamedLink: true, includePath: true) == named
            else { throw WorkspaceItemMutationFailure.unreadable }
        }
        try validateNamed()
        hooks.emit(.willUnlinkDirectorySource(fd.rawValue, createdURL))
        try validateNamed()
        hooks.emit(.willRemoveVerifiedDirectorySource(fd.rawValue, createdURL))

        guard createdPath.withCStringPreservingErrno({ Darwin.rmdir($0) }) == 0 else {
            throw WorkspaceItemMutationFailure.unreadable
        }
        var missing = stat()
        guard createdPath.withCStringPreservingErrno({ Darwin.lstat($0, &missing) }) != 0, errno == ENOENT else {
            throw WorkspaceItemMutationFailure.unreadable
        }
        let unlinked = try captureSnapshot(descriptor: fd.rawValue, requiresNamedLink: false, includePath: true)
        guard unlinked.matchesIdentityAndAttributes(named) else { throw WorkspaceItemMutationFailure.unreadable }
        return WorkspaceDirectoryCloneSource(
            descriptor: fd.takeRawValue(),
            policy: unlinked.policy,
            reportedPath: unlinked.reportedPath
        )
    }

    static func validateUnlinkedSource(_ source: WorkspaceDirectoryCloneSource, expectedDevice: UInt64) throws {
        let snap = try captureSnapshot(descriptor: source.descriptor, requiresNamedLink: false, includePath: true)
        guard snap.identity.device == expectedDevice else { throw WorkspaceItemMutationFailure.crossDevice }
        guard snap.policy == source.policy, snap.reportedPath == source.reportedPath else {
            throw WorkspaceItemMutationFailure.unreadable
        }
    }

    static func captureCreatedDirectoryPolicy(descriptor: Int32) throws -> WorkspaceDirectoryClonePolicy {
        do { return try captureSnapshot(descriptor: descriptor, requiresNamedLink: false, includePath: false).policy
        } catch {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    static func validateCreatedDirectory(descriptor: Int32, expecting policy: WorkspaceDirectoryClonePolicy) throws {
        guard try captureCreatedDirectoryPolicy(descriptor: descriptor) == policy else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    private static func captureSnapshot(descriptor: Int32, requiresNamedLink: Bool,
                                        includePath: Bool) throws -> Snapshot
    {
        _ = try descriptorExtendedAttributes(descriptor)
        let beforePath = try includePath ? reportedPath(descriptor) : Data()
        guard let before = DarwinFS.fstat(descriptor), DarwinFS.isDirectory(before),
              before.st_uid == Darwin.geteuid(), (before.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU,
              !requiresNamedLink || before.st_nlink == 2, before.st_flags == 0,
              try directoryDescriptorIsEmpty(descriptor)
        else { throw WorkspaceItemMutationFailure.unreadable }

        let beforeAttrs = try descriptorExtendedAttributes(descriptor)
        let afterAttrs = try descriptorExtendedAttributes(descriptor)
        guard beforeAttrs == afterAttrs else { throw WorkspaceItemMutationFailure.unreadable }

        let afterPath = try includePath ? reportedPath(descriptor) : Data()
        guard let after = DarwinFS.fstat(descriptor),
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_mode == after.st_mode, before.st_uid == after.st_uid,
              before.st_gid == after.st_gid, before.st_nlink == after.st_nlink,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              before.st_flags == after.st_flags, beforePath == afterPath
        else { throw WorkspaceItemMutationFailure.unreadable }

        return Snapshot(
            identity: DarwinFS.identity(from: after), mode: after.st_mode, owner: after.st_uid,
            group: after.st_gid, flags: after.st_flags,
            policy: .init(
                changeSeconds: Int64(after.st_ctimespec.tv_sec),
                changeNanoseconds: Int64(after.st_ctimespec.tv_nsec),
                extendedAttributes: afterAttrs
            ),
            reportedPath: afterPath
        )
    }

    private static func reportedPath(_ descriptor: Int32) throws -> Data {
        guard let path = DarwinFS.descriptorReportedPath(descriptor)
        else { throw WorkspaceItemMutationFailure.unreadable }
        return path
    }

    private static func descriptorExtendedAttributes(_ descriptor: Int32) throws
        -> [String: WorkspaceDirectoryExtendedAttributeValue]
    {
        let count = Darwin.flistxattr(descriptor, nil, 0, 0)
        guard count >= 0 else { throw WorkspaceAnchoredFileSystemError.unreadable }
        guard count > 0 else { return [:] }
        var buf = [CChar](repeating: 0, count: count)
        guard buf
            .withUnsafeMutableBufferPointer({ Darwin.flistxattr(descriptor, $0.baseAddress, $0.count, 0) }) == count
        else {
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        var attributes: [String: WorkspaceDirectoryExtendedAttributeValue] = [:]
        for slice in buf.map({ UInt8(bitPattern: $0) }).split(separator: 0) {
            guard let name = String(bytes: slice, encoding: .utf8), allowedXattrs.contains(name) else {
                throw WorkspaceAnchoredFileSystemError.unreadable
            }
            let size = name.withCStringPreservingErrno { Darwin.fgetxattr(descriptor, $0, nil, 0, 0, 0) }
            if size < 0, errno == EPERM || errno == EACCES { attributes[name] = .accessControlled; continue }
            guard size >= 0 else { throw WorkspaceAnchoredFileSystemError.unreadable }
            var value = Data(count: size)
            let got = name.withCStringPreservingErrno { namePtr in
                value.withUnsafeMutableBytes { Darwin.fgetxattr(descriptor, namePtr, $0.baseAddress, $0.count, 0, 0) }
            }
            guard got == size else { throw WorkspaceAnchoredFileSystemError.unreadable }
            attributes[name] = .readable(value)
        }
        return attributes
    }

    private static func directoryDescriptorIsEmpty(_ descriptor: Int32) throws -> Bool {
        do {
            return try DarwinFS.withDirectoryStream(descriptor) { dir in
                Darwin.rewinddir(dir)
                errno = 0
                while let entry = Darwin.readdir(dir) {
                    let name = withUnsafePointer(to: &entry.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                    }
                    if name != ".", name != ".." { return false }
                }
                guard errno == 0 else { throw WorkspaceItemMutationFailure.unreadable }
                return true
            }
        } catch {
            throw WorkspaceItemMutationFailure.unreadable
        }
    }
}
