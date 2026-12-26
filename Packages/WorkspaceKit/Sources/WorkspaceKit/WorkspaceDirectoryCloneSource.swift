import Darwin
import Foundation

final class WorkspaceDirectoryCloneSource {
    let descriptor: Int32
    let policy: WorkspaceDirectoryClonePolicy
    let reportedPath: Data

    init(descriptor: Int32, policy: WorkspaceDirectoryClonePolicy, reportedPath: Data) {
        self.descriptor = descriptor
        self.policy = policy
        self.reportedPath = reportedPath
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
        _ body: (WorkspaceDirectoryCloneSource) throws -> T
    ) throws -> T {
        lock.lock()
        defer { lock.unlock() }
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

    func resetForTesting() {
        lock.lock()
        defer { lock.unlock() }
        sourcesByDevice.removeAll()
    }
}

enum WorkspaceDirectoryExtendedAttributeValue: Equatable {
    case readable(Data)
    case accessControlled
}

struct WorkspaceDirectoryClonePolicy: Equatable {
    let changeSeconds: Int64
    let changeNanoseconds: Int64
    let extendedAttributes: [String: WorkspaceDirectoryExtendedAttributeValue]
}

struct WorkspaceDirectoryCloneResult { let sourceRemainedExact: Bool }

enum WorkspaceDirectoryCloneSourceSupport {
    private static let allowedXattrs: Set<String> = [
        "com.apple.macl", "com.apple.provenance", "com.apple.quarantine",
    ]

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
        appropriateFor destination: WorkspaceFileSystemLocation,
        hooks: WorkspaceItemCreationHooks
    ) throws -> WorkspaceDirectoryCloneSource {
        let createdURL = try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination.rootURL, create: true
        )
        let createdPath = try WorkspaceLiteralFileURL.absolutePath(of: createdURL)
        let raw = createdPath.withCStringPreservingErrno { Darwin.open(
            $0,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        ) }
        guard let descriptor = OwnedFD(taking: raw) else { throw WorkspaceItemMutationFailure.unreadable }

        let named = try captureSnapshot(descriptor: descriptor.rawValue, requiresNamedLink: true, includePath: true)
        try validateNamed(at: createdURL, expecting: named)
        hooks.emit(.willUnlinkDirectorySource(descriptor.rawValue, createdURL))
        try validateNamed(at: createdURL, expecting: named)
        hooks.emit(.willRemoveVerifiedDirectorySource(descriptor.rawValue, createdURL))

        guard createdPath.withCStringPreservingErrno({ Darwin.rmdir($0) }) == 0 else {
            throw WorkspaceItemMutationFailure.unreadable
        }
        var missingStatus = stat()
        guard createdPath.withCStringPreservingErrno({ Darwin.lstat($0, &missingStatus) }) != 0, errno == ENOENT else {
            throw WorkspaceItemMutationFailure.unreadable
        }
        let unlinked = try captureSnapshot(descriptor: descriptor.rawValue, requiresNamedLink: false, includePath: true)
        guard unlinked.matchesIdentityAndAttributes(named) else { throw WorkspaceItemMutationFailure.unreadable }

        return WorkspaceDirectoryCloneSource(
            descriptor: descriptor.takeRawValue(), policy: unlinked.policy, reportedPath: unlinked.reportedPath
        )
    }

    static func validateUnlinkedSource(_ source: WorkspaceDirectoryCloneSource, expectedDevice: UInt64) throws {
        let snapshot = try captureSnapshot(descriptor: source.descriptor, requiresNamedLink: false, includePath: true)
        guard snapshot.identity.device == expectedDevice else { throw WorkspaceItemMutationFailure.crossDevice }
        guard snapshot.policy == source.policy, snapshot.reportedPath == source.reportedPath else {
            throw WorkspaceItemMutationFailure.unreadable
        }
    }

    static func captureCreatedDirectoryPolicy(descriptor: Int32) throws -> WorkspaceDirectoryClonePolicy {
        do {
            return try captureSnapshot(descriptor: descriptor, requiresNamedLink: false, includePath: false).policy
        } catch {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    static func validateCreatedDirectory(descriptor: Int32, expecting policy: WorkspaceDirectoryClonePolicy) throws {
        guard try captureCreatedDirectoryPolicy(descriptor: descriptor) == policy else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }

    private static func validateNamed(at url: URL, expecting expected: Snapshot) throws {
        let path = try WorkspaceLiteralFileURL.absolutePath(of: url)
        let raw = path.withCStringPreservingErrno { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW) }
        guard let fd = OwnedFD(taking: raw) else { throw WorkspaceItemMutationFailure.unreadable }
        guard try captureSnapshot(descriptor: fd.rawValue, requiresNamedLink: true, includePath: true) == expected
        else {
            throw WorkspaceItemMutationFailure.unreadable
        }
    }

    private static func captureSnapshot(descriptor: Int32, requiresNamedLink: Bool,
                                        includePath: Bool) throws -> Snapshot
    {
        _ = try descriptorExtendedAttributes(descriptor)
        let beforePath = includePath ? try descriptorReportedPath(descriptor) : Data()
        var before = stat()
        guard Darwin.fstat(descriptor, &before) == 0,
              (before.st_mode & S_IFMT) == S_IFDIR,
              before.st_uid == Darwin.geteuid(),
              (before.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)) == S_IRWXU,
              !requiresNamedLink || before.st_nlink == 2,
              before.st_flags == 0,
              try directoryDescriptorIsEmpty(descriptor)
        else { throw WorkspaceItemMutationFailure.unreadable }

        let beforeAttrs = try descriptorExtendedAttributes(descriptor)
        let afterAttrs = try descriptorExtendedAttributes(descriptor)
        guard beforeAttrs == afterAttrs else { throw WorkspaceItemMutationFailure.unreadable }

        var after = stat()
        let afterPath = includePath ? try descriptorReportedPath(descriptor) : Data()
        guard Darwin.fstat(descriptor, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_mode == after.st_mode, before.st_uid == after.st_uid,
              before.st_gid == after.st_gid, before.st_nlink == after.st_nlink,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              before.st_flags == after.st_flags,
              beforePath == afterPath
        else { throw WorkspaceItemMutationFailure.unreadable }

        return Snapshot(
            identity: DarwinFS.identity(from: after), mode: after.st_mode, owner: after.st_uid,
            group: after.st_gid, flags: after.st_flags,
            policy: WorkspaceDirectoryClonePolicy(
                changeSeconds: Int64(after.st_ctimespec.tv_sec),
                changeNanoseconds: Int64(after.st_ctimespec.tv_nsec),
                extendedAttributes: afterAttrs
            ),
            reportedPath: afterPath
        )
    }

    private static func descriptorExtendedAttributes(_ descriptor: Int32) throws
        -> [String: WorkspaceDirectoryExtendedAttributeValue]
    {
        let count = Darwin.flistxattr(descriptor, nil, 0, 0)
        guard count >= 0 else { throw WorkspaceAnchoredFileSystemError.unreadable }
        guard count > 0 else { return [:] }
        var buffer = [CChar](repeating: 0, count: count)
        let readCount = buffer.withUnsafeMutableBufferPointer { Darwin.flistxattr(
            descriptor,
            $0.baseAddress,
            $0.count,
            0
        ) }
        guard readCount == count else { throw WorkspaceAnchoredFileSystemError.unreadable }
        let names = try buffer.map { UInt8(bitPattern: $0) }.split(separator: 0).map { slice -> String in
            guard let name = String(bytes: slice, encoding: .utf8) else {
                throw WorkspaceAnchoredFileSystemError.unreadable
            }
            return name
        }
        guard names.allSatisfy(allowedXattrs.contains) else { throw WorkspaceAnchoredFileSystemError.unreadable }

        var attributes: [String: WorkspaceDirectoryExtendedAttributeValue] = [:]
        for name in names {
            let size = name.withCStringPreservingErrno { Darwin.fgetxattr(descriptor, $0, nil, 0, 0, 0) }
            if size < 0, errno == EPERM || errno == EACCES {
                attributes[name] = .accessControlled
                continue
            }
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

    private static func descriptorReportedPath(_ descriptor: Int32) throws -> Data {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_FULLPATH)
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) + 32)
        guard buffer
            .withUnsafeMutableBytes({ Darwin.fgetattrlist(descriptor, &attributes, $0.baseAddress, $0.count, 0) }) == 0
        else {
            throw WorkspaceItemMutationFailure.unreadable
        }
        let path = buffer.withUnsafeBytes { bytes -> Data? in
            let lengthSize = MemoryLayout<UInt32>.size
            let referenceSize = MemoryLayout<attrreference_t>.size
            guard bytes.count >= lengthSize + referenceSize else { return nil }
            let returnedLength = Int(bytes.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            guard returnedLength >= lengthSize + referenceSize, returnedLength <= bytes.count else { return nil }
            let dataOffset = Int(bytes.loadUnaligned(fromByteOffset: lengthSize, as: Int32.self))
            let pathLength = Int(bytes.loadUnaligned(
                fromByteOffset: lengthSize + MemoryLayout<Int32>.size,
                as: UInt32.self
            ))
            let pathStart = lengthSize + dataOffset
            guard pathLength > 1, pathStart >= lengthSize + referenceSize,
                  pathStart <= returnedLength, pathLength <= returnedLength - pathStart
            else { return nil }
            let slice = bytes[pathStart ..< pathStart + pathLength]
            guard slice.first == 0x2F, slice.last == 0, !slice.dropLast().contains(0) else { return nil }
            return Data(slice.dropLast())
        }
        guard let path else { throw WorkspaceItemMutationFailure.unreadable }
        return path
    }

    private static func directoryDescriptorIsEmpty(_ descriptor: Int32) throws -> Bool {
        let duplicated = Darwin.fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        guard duplicated >= 0 else { throw WorkspaceItemMutationFailure.unreadable }
        guard let dir = Darwin.fdopendir(duplicated) else {
            Darwin.close(duplicated)
            throw WorkspaceItemMutationFailure.unreadable
        }
        defer { Darwin.closedir(dir) }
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
}
