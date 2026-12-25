import CryptoKit
import Darwin
import Foundation
import WorkspaceCore

/// Noncopyable RAII wrapper around a POSIX file descriptor.
/// Guarantees automatic close on scope exit and `FD_CLOEXEC`-safe duplication.
struct OwnedFD: ~Copyable, Sendable {
    let rawValue: Int32

    init(rawValue: Int32) {
        precondition(rawValue >= 0, "OwnedFD requires a non-negative descriptor")
        self.rawValue = rawValue
    }

    init?(taking rawValue: Int32) {
        guard rawValue >= 0 else { return nil }
        self.rawValue = rawValue
    }

    func duplicate() throws -> OwnedFD {
        let duplicated = Darwin.fcntl(rawValue, F_DUPFD_CLOEXEC, 0)
        guard duplicated >= 0 else { throw WorkspaceAnchoredFileSystemError.unreadable }
        return OwnedFD(rawValue: duplicated)
    }

    consuming func takeRawValue() -> Int32 {
        let fd = rawValue
        discard self
        return fd
    }

    consuming func close() {
        Darwin.close(rawValue)
        discard self
    }

    deinit {
        Darwin.close(rawValue)
    }
}

/// Shareable immutable owner of one `OwnedFD` so value types (`WorkspaceFileSystemRootAuthority`)
/// retain descriptor lifetime safely across `Sendable` copies without `@unchecked Sendable`.
final class RetainedDescriptor: Sendable {
    private let descriptor: OwnedFD

    init(_ descriptor: consuming OwnedFD) {
        self.descriptor = descriptor
    }

    func withDescriptor<T: ~Copyable>(_ body: (Int32) throws -> T) rethrows -> T {
        try body(descriptor.rawValue)
    }
}

/// Fast, zero-copy lowercase hexadecimal SHA-256 helpers using a stack lookup table.
enum SHA256Hex {
    private static let table: [UInt8] = Array("0123456789abcdef".utf8)

    static func hexString(from digest: SHA256.Digest) -> String {
        var bytes = [UInt8](repeating: 0, count: 64)
        var offset = 0
        for byte in digest {
            bytes[offset] = table[Int(byte >> 4)]
            bytes[offset + 1] = table[Int(byte & 0x0F)]
            offset += 2
        }
        return String(bytes: bytes, encoding: .utf8) ?? ""
    }

    static func digest(of data: Data) -> String {
        hexString(from: SHA256.hash(data: data))
    }

    static func digest(of buffer: UnsafeRawBufferPointer) -> String {
        var hasher = SHA256()
        hasher.update(bufferPointer: buffer)
        return hexString(from: hasher.finalize())
    }

    static func digest(of text: String) -> (digest: String, utf8ByteCount: Int) {
        var contiguous = text
        return contiguous.withUTF8 { bytes in
            (digest(of: UnsafeRawBufferPointer(bytes)), bytes.count)
        }
    }

    static func digest(descriptor: Int32) throws -> String {
        var hasher = SHA256()
        _ = try DarwinFS.readChunks(descriptor: descriptor) { chunk, _ in
            hasher.update(bufferPointer: chunk)
            return true
        }
        return hexString(from: hasher.finalize())
    }
}

/// Shared low-level POSIX / Darwin metadata, I/O, and `getattrlist` helpers.
enum DarwinFS {
    struct PathAttributes: Equatable {
        let path: [UInt8]
        let identity: WorkspaceFileSystemIdentity
        let isDirectory: Bool

        static func parse(_ reply: UnsafeRawBufferPointer) -> PathAttributes? {
            let deviceOffset = MemoryLayout<UInt32>.size
            let typeOffset = deviceOffset + MemoryLayout<dev_t>.size
            let fileIDOffset = typeOffset + MemoryLayout<fsobj_type_t>.size
            let referenceOffset = fileIDOffset + MemoryLayout<UInt64>.size
            let headerSize = referenceOffset + MemoryLayout<attrreference_t>.size
            guard reply.count >= headerSize else { return nil }
            let returnedLength = Int(reply.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            guard returnedLength >= headerSize, returnedLength <= reply.count else { return nil }
            let device = reply.loadUnaligned(fromByteOffset: deviceOffset, as: dev_t.self)
            let type = reply.loadUnaligned(fromByteOffset: typeOffset, as: fsobj_type_t.self)
            let fileID = reply.loadUnaligned(fromByteOffset: fileIDOffset, as: UInt64.self)
            let dataOffset = Int(reply.loadUnaligned(fromByteOffset: referenceOffset, as: Int32.self))
            let dataLength = Int(reply.loadUnaligned(
                fromByteOffset: referenceOffset + MemoryLayout<Int32>.size,
                as: UInt32.self
            ))
            let start = referenceOffset + dataOffset
            guard dataLength > 1,
                  start >= headerSize,
                  start <= returnedLength,
                  dataLength <= returnedLength - start
            else { return nil }
            let bytes = reply[start ..< start + dataLength]
            guard bytes.first == 0x2F, bytes.last == 0, !bytes.dropLast().contains(0) else { return nil }
            return PathAttributes(
                path: Array(bytes.dropLast()),
                identity: WorkspaceFileSystemIdentity(device: deviceID(device), inode: fileID),
                isDirectory: type == fsobj_type_t(VDIR.rawValue)
            )
        }
    }

    static func deviceID(_ device: dev_t) -> UInt64 {
        UInt64(UInt32(bitPattern: device))
    }

    static func identity(from status: stat) -> WorkspaceFileSystemIdentity {
        WorkspaceFileSystemIdentity(device: deviceID(status.st_dev), inode: UInt64(status.st_ino))
    }

    static func metadata(from status: stat) -> WorkspaceCoherentFileMetadata {
        WorkspaceCoherentFileMetadata(
            identity: identity(from: status),
            byteCount: Int64(status.st_size),
            modificationSeconds: Int64(status.st_mtimespec.tv_sec),
            modificationNanoseconds: Int64(status.st_mtimespec.tv_nsec),
            changeSeconds: Int64(status.st_ctimespec.tv_sec),
            changeNanoseconds: Int64(status.st_ctimespec.tv_nsec)
        )
    }

    static func isRegularFile(_ status: stat) -> Bool {
        (status.st_mode & S_IFMT) == S_IFREG
    }

    static func syncDescriptor(_ descriptor: Int32) -> Int32 {
        while true {
            let result = Darwin.fsync(descriptor)
            if result < 0, errno == EINTR { continue }
            return result
        }
    }

    static func readAllBytes(
        descriptor: Int32,
        maximumByteCount: Int?,
        hintCapacity: Int = 0,
        hooks: WorkspaceAnchoredFileSystem.Hooks = .production
    ) throws -> Data {
        let maximum = maximumByteCount.map { max(0, $0) }
        let target = maximum.map { min(max(0, hintCapacity), $0) } ?? max(0, hintCapacity)
        if !hooks.hasTestInstrumentation, target > 0, target <= 1024 * 1024 {
            let cap = maximum.map { min(target + 1, $0) } ?? (target + 1)
            var data = Data(count: cap)
            var total = 0
            while total < cap {
                try WorkspaceAnchoredFileSystem.checkCancellation()
                let count = data.withUnsafeMutableBytes { raw in
                    Darwin.read(descriptor, raw.baseAddress!.advanced(by: total), cap - total)
                }
                if count == 0 {
                    data.count = total
                    return data
                }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw WorkspaceAnchoredFileSystemError.unreadable
                }
                total += count
            }
            if maximum == nil {
                var overflow = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    try WorkspaceAnchoredFileSystem.checkCancellation()
                    let count = overflow.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
                    if count == 0 { break }
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw WorkspaceAnchoredFileSystemError.unreadable
                    }
                    data.append(contentsOf: overflow.prefix(count))
                }
            }
            return data
        }
        var data = Data()
        if target > 0, target <= 16 * 1024 * 1024 { data.reserveCapacity(target) }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var chunkIndex = 0
        while maximum.map({ data.count < $0 }) ?? true {
            try WorkspaceAnchoredFileSystem.checkCancellation()
            let requested = maximum.map { min(buffer.count, $0 - data.count) } ?? buffer.count
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, requested) }
            if count == 0 { return data }
            if count < 0 {
                if errno == EINTR { continue }
                throw WorkspaceAnchoredFileSystemError.unreadable
            }
            data.append(contentsOf: buffer.prefix(count))
            hooks.emit(.readChunk(chunkIndex, requested, count))
            chunkIndex += 1
        }
        try WorkspaceAnchoredFileSystem.checkCancellation()
        return data
    }

    static func writeAllBytes(_ data: Data, descriptor: Int32, checkCancellation: Bool = true) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                if checkCancellation { try WorkspaceAnchoredFileSystem.checkCancellation() }
                let count = Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                if count < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    throw WorkspaceAnchoredFileSystem.writeFailure(errorNumber: code, otherwise: .unreadable)
                }
                guard count > 0 else { throw WorkspaceAnchoredFileSystemError.unreadable }
                offset += count
            }
        }
    }

    static func readChunks(
        descriptor: Int32,
        visit: (UnsafeRawBufferPointer, Int) -> Bool
    ) throws -> Int? {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var offset: off_t = 0
        while true {
            try WorkspaceAnchoredFileSystem.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { Darwin.pread(descriptor, $0.baseAddress, $0.count, offset) }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw WorkspaceAnchoredFileSystemError.unreadable
            }
            let keepGoing = buffer.withUnsafeBytes {
                visit(UnsafeRawBufferPointer(rebasing: $0.prefix(count)), Int(offset))
            }
            if !keepGoing { return nil }
            offset += off_t(count)
        }
        return Int(offset)
    }

    static func fileContentsMatch(descriptor: Int32, expected: UnsafeRawBufferPointer) throws -> Bool {
        let length = try readChunks(descriptor: descriptor) { chunk, offset in
            guard offset <= expected.count - chunk.count else { return false }
            return memcmp(expected.baseAddress! + offset, chunk.baseAddress!, chunk.count) == 0
        }
        return length == expected.count
    }

    /// Reads the stored entry name (`ATTR_CMN_NAME`) in O(1) without directory listing.
    static func storedEntryName(parentDescriptor: Int32, leaf: String) throws -> [UInt8]? {
        try WorkspaceAnchoredFileSystem.requireSingleComponent(leaf)
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_NAME)
        let headerSize = MemoryLayout<UInt32>.size + MemoryLayout<attrreference_t>.size
        var reply = [UInt8](repeating: 0, count: headerSize + Int(MAXPATHLEN))
        let result = reply.withUnsafeMutableBytes { buffer in
            leaf.withCStringPreservingErrno {
                Darwin.getattrlistat(
                    parentDescriptor, $0, &attributes, buffer.baseAddress, buffer.count, UInt(FSOPT_NOFOLLOW)
                )
            }
        }
        guard result == 0 else {
            if errno == ENOENT { return nil }
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        return try reply.withUnsafeBytes { bytes -> [UInt8] in
            let lengthSize = MemoryLayout<UInt32>.size
            guard bytes.count >= headerSize else { throw WorkspaceAnchoredFileSystemError.unreadable }
            let returnedLength = Int(bytes.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            guard returnedLength >= headerSize, returnedLength <= bytes.count else {
                throw WorkspaceAnchoredFileSystemError.unreadable
            }
            let dataOffset = bytes.loadUnaligned(fromByteOffset: lengthSize, as: Int32.self)
            let dataLength = bytes.loadUnaligned(fromByteOffset: lengthSize + MemoryLayout<Int32>.size, as: UInt32.self)
            let start = lengthSize + Int(dataOffset)
            let end = start + Int(dataLength)
            guard dataOffset >= Int32(MemoryLayout<attrreference_t>.size), dataLength >= 2,
                  end <= returnedLength, bytes[end - 1] == 0
            else {
                throw WorkspaceAnchoredFileSystemError.unreadable
            }
            let name = Array(bytes[start ..< end - 1])
            guard !name.contains(0) else { throw WorkspaceAnchoredFileSystemError.unreadable }
            return name
        }
    }

    static func volumeWriteCapabilities(descriptor: Int32) -> WorkspaceAnchoredFileSystem.VolumeWriteCapabilities? {
        var fileSystem = statfs()
        guard Darwin.fstatfs(descriptor, &fileSystem) == 0 else { return nil }
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        let lengthSize = MemoryLayout<UInt32>.size
        let wordSize = MemoryLayout<UInt32>.size
        let replySize = lengthSize + MemoryLayout<vol_capabilities_attr_t>.size
        var reply = [UInt8](repeating: 0, count: replySize)
        guard reply
            .withUnsafeMutableBytes({ Darwin.fgetattrlist(descriptor, &attributes, $0.baseAddress, $0.count, 0) }) == 0
        else {
            return nil
        }
        return reply.withUnsafeBytes { bytes in
            let returnedLength = Int(bytes.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            guard returnedLength >= replySize else { return nil }
            let idx = Int(VOL_CAPABILITIES_INTERFACES)
            let caps = bytes.loadUnaligned(fromByteOffset: lengthSize + idx * wordSize, as: UInt32.self)
            let valid = bytes.loadUnaligned(
                fromByteOffset: lengthSize + MemoryLayout<vol_capabilities_set_t>.size + idx * wordSize,
                as: UInt32.self
            )
            let has: (Int32) -> Bool = { bit in let mask = UInt32(bit); return valid & mask != 0 && caps & mask != 0 }
            return WorkspaceAnchoredFileSystem.VolumeWriteCapabilities(
                isReadOnly: fileSystem.f_flags & UInt32(MNT_RDONLY) != 0,
                exclusiveRename: has(VOL_CAP_INT_RENAME_EXCL),
                swapRename: has(VOL_CAP_INT_RENAME_SWAP)
            )
        }
    }

    /// Best-effort copy of xattrs (with `ERANGE` retry), extended ACL, and creation time.
    static func copyPreservedMetadata(from source: Int32, to destination: Int32) {
        copyExtendedAttributes(from: source, to: destination)
        if let acl = acl_get_fd_np(source, ACL_TYPE_EXTENDED) {
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            _ = acl_set_fd_np(destination, acl, ACL_TYPE_EXTENDED)
        }
        copyCreationDate(from: source, to: destination)
    }

    static func isPreservedExtendedAttribute(_ name: String) -> Bool {
        !(name == "com.apple.macl"
            || name == "com.apple.provenance"
            || name == "com.apple.decmpfs"
            || name.hasPrefix("com.apple.system."))
    }

    private static func copyExtendedAttributes(from source: Int32, to destination: Int32) {
        var nameBuffer: [CChar] = []
        var listed = 0
        for _ in 0 ..< 3 {
            let listSize = Darwin.flistxattr(source, nil, 0, 0)
            guard listSize > 0 else { return }
            nameBuffer = [CChar](repeating: 0, count: listSize)
            listed = Darwin.flistxattr(source, &nameBuffer, listSize, 0)
            if listed >= 0 { break }
            guard errno == ERANGE else { return }
        }
        guard listed > 0 else { return }

        nameBuffer.withUnsafeBufferPointer { raw in
            guard let base = raw.baseAddress else { return }
            var start = 0
            for index in 0 ..< listed where raw[index] == 0 {
                let name = String(cString: base.advanced(by: start))
                start = index + 1
                guard !name.isEmpty, isPreservedExtendedAttribute(name) else { continue }
                copyExtendedAttribute(named: name, from: source, to: destination)
            }
        }
    }

    private static func copyExtendedAttribute(named name: String, from source: Int32, to destination: Int32) {
        for _ in 0 ..< 3 {
            let size = name.withCStringPreservingErrno { Darwin.fgetxattr(source, $0, nil, 0, 0, 0) }
            guard size >= 0 else { return }
            var value = [UInt8](repeating: 0, count: max(size, 1))
            let read = name.withCStringPreservingErrno { Darwin.fgetxattr(source, $0, &value, size, 0, 0) }
            if read < 0, errno == ERANGE { continue }
            guard read == size else { return }
            _ = name.withCStringPreservingErrno { Darwin.fsetxattr(destination, $0, value, size, 0, 0) }
            return
        }
    }

    private static func copyCreationDate(from source: Int32, to destination: Int32) {
        var attributes = attrlist()
        attributes.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
        let lengthSize = MemoryLayout<UInt32>.size
        var buffer = [UInt8](repeating: 0, count: lengthSize + MemoryLayout<timespec>.size)
        let read = buffer
            .withUnsafeMutableBytes { Darwin.fgetattrlist(source, &attributes, $0.baseAddress, $0.count, 0) }
        let returnedLength = buffer.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        guard read == 0, Int(returnedLength) >= buffer.count else { return }
        var creationTime = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: lengthSize, as: timespec.self) }
        _ = withUnsafeMutablePointer(to: &creationTime) {
            Darwin.fsetattrlist(destination, &attributes, $0, MemoryLayout<timespec>.size, 0)
        }
    }
}

extension String {
    /// Restores the `errno` that `body` left so temporary UTF-8 buffer teardown cannot clobber it.
    func withCStringPreservingErrno<Result>(_ body: (UnsafePointer<CChar>) throws -> Result) rethrows -> Result {
        var bodyErrno = errno
        defer { errno = bodyErrno }
        return try withCString { pointer in
            defer { bodyErrno = errno }
            return try body(pointer)
        }
    }
}
