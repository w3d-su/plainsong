import CryptoKit
import Darwin
import Foundation
import WorkspaceCore

/// Noncopyable RAII wrapper around a POSIX file descriptor with `FD_CLOEXEC`-safe duplication.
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
        guard let fd = OwnedFD(taking: Darwin.fcntl(rawValue, F_DUPFD_CLOEXEC, 0)) else {
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        return fd
    }

    consuming func takeRawValue() -> Int32 {
        let fd = rawValue; discard self; return fd
    }

    consuming func close() {
        Darwin.close(rawValue); discard self
    }

    deinit { Darwin.close(rawValue) }
}

/// Shareable immutable owner of one `OwnedFD` across `Sendable` copies without `@unchecked Sendable`.
final class RetainedDescriptor: Sendable {
    private let descriptor: OwnedFD
    init(_ descriptor: consuming OwnedFD) {
        self.descriptor = descriptor
    }

    func withDescriptor<T: ~Copyable>(_ body: (Int32) throws -> T) rethrows -> T {
        try body(descriptor.rawValue)
    }
}

/// Fast lowercase hexadecimal SHA-256 helpers using a stack lookup table.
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
        var copy = text
        return copy.withUTF8 { (digest(of: UnsafeRawBufferPointer($0)), $0.count) }
    }

    static func digest(descriptor: Int32) throws -> String {
        var hasher = SHA256()
        _ = try DarwinFS
            .readChunks(descriptor: descriptor) { chunk, _ in hasher.update(bufferPointer: chunk); return true }
        return hexString(from: hasher.finalize())
    }
}

/// Shared low-level POSIX / Darwin metadata, I/O, and `getattrlist` helpers.
enum DarwinFS {
    static func deviceID(_ device: dev_t) -> UInt64 {
        UInt64(UInt32(bitPattern: device))
    }

    static func identity(from status: stat) -> WorkspaceFileSystemIdentity {
        WorkspaceFileSystemIdentity(device: deviceID(status.st_dev), inode: UInt64(status.st_ino))
    }

    static func metadata(from status: stat) -> WorkspaceCoherentFileMetadata {
        WorkspaceCoherentFileMetadata(
            identity: identity(from: status), byteCount: Int64(status.st_size),
            modificationSeconds: Int64(status.st_mtimespec.tv_sec),
            modificationNanoseconds: Int64(status.st_mtimespec.tv_nsec),
            changeSeconds: Int64(status.st_ctimespec.tv_sec), changeNanoseconds: Int64(status.st_ctimespec.tv_nsec)
        )
    }

    static func isRegularFile(_ status: stat) -> Bool {
        (status.st_mode & S_IFMT) == S_IFREG
    }

    static func isDirectory(_ status: stat) -> Bool {
        (status.st_mode & S_IFMT) == S_IFDIR
    }

    static func fstat(_ descriptor: Int32) -> stat? {
        var st = stat()
        return Darwin.fstat(descriptor, &st) == 0 ? st : nil
    }

    static func fstatat(_ dirFD: Int32, _ path: String, flags: Int32) -> stat? {
        var st = stat()
        return path.withCStringPreservingErrno { Darwin.fstatat(dirFD, $0, &st, flags) } == 0 ? st : nil
    }

    static func openat(_ dirFD: Int32, _ path: String, flags: Int32, mode: mode_t = 0) -> Int32 {
        path.withCStringPreservingErrno {
            mode == 0 ? Darwin.openat(dirFD, $0, flags) : Darwin.openat(dirFD, $0, flags, mode)
        }
    }

    static func renameNoFollow(
        from srcFD: Int32, _ src: String, to dstFD: Int32, _ dst: String, flags: UInt32
    ) -> Int32 {
        src.withCStringPreservingErrno { srcPtr in
            dst.withCStringPreservingErrno { dstPtr in
                Darwin.renameatx_np(srcFD, srcPtr, dstFD, dstPtr, flags | UInt32(RENAME_NOFOLLOW_ANY))
            }
        }
    }

    static func unlinkat(_ dirFD: Int32, _ name: String, flags: Int32 = 0) -> Int32 {
        name.withCStringPreservingErrno { Darwin.unlinkat(dirFD, $0, flags) }
    }

    static func syncDescriptor(_ descriptor: Int32) -> Int32 {
        while true {
            let result = Darwin.fsync(descriptor)
            if result < 0, errno == EINTR { continue }
            return result
        }
    }

    static func openError(parentFD: Int32, path: String, code: Int32) -> WorkspaceAnchoredFileSystemError {
        if let st = fstatat(parentFD, path, flags: AT_SYMLINK_NOFOLLOW), (st.st_mode & S_IFMT) == S_IFLNK {
            return .symbolicLink
        }
        return switch code {
        case ENOENT, ENOTDIR: .missing
        case ELOOP: .symbolicLink
        default: .unreadable
        }
    }

    static func withDirectoryStream<T>(_ descriptor: Int32,
                                       _ body: (UnsafeMutablePointer<DIR>) throws -> T) throws -> T
    {
        let dupFD = Darwin.fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        guard dupFD >= 0, let dir = Darwin.fdopendir(dupFD) else {
            let code = errno
            if dupFD >= 0 { Darwin.close(dupFD) }
            errno = code
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        defer { Darwin.closedir(dir) }
        return try body(dir)
    }

    static func readAllBytes(
        descriptor: Int32, maximumByteCount: Int?, hintCapacity: Int = 0,
        hooks: WorkspaceAnchoredFileSystem.Hooks = .production
    ) throws -> Data {
        let maximum = maximumByteCount.map { max(0, $0) }
        let target = maximum.map { min(max(0, hintCapacity), $0) } ?? max(0, hintCapacity)
        if !hooks.hasTestInstrumentation, (1 ... 1024 * 1024).contains(target) {
            return try readAllBytesFastPath(descriptor: descriptor, target: target, maximum: maximum)
        }
        var data = Data()
        if (1 ... 16 * 1024 * 1024).contains(target) { data.reserveCapacity(target) }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var chunkIndex = 0
        while maximum.map({ data.count < $0 }) ?? true {
            let requested = maximum.map { min(buffer.count, $0 - data.count) } ?? buffer.count
            let count = try readOnce(descriptor, into: &buffer, count: requested)
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
            hooks.emit(.readChunk(chunkIndex, requested, count))
            chunkIndex += 1
        }
        try WorkspaceAnchoredFileSystem.checkCancellation()
        return data
    }

    private static func readAllBytesFastPath(descriptor: Int32, target: Int, maximum: Int?) throws -> Data {
        let cap = maximum.map { min(target + 1, $0) } ?? (target + 1)
        var data = Data(count: cap)
        var total = 0
        while total < cap {
            try WorkspaceAnchoredFileSystem.checkCancellation()
            let count = data.withUnsafeMutableBytes { Darwin.read(
                descriptor,
                $0.baseAddress!.advanced(by: total),
                cap - total
            ) }
            if count == 0 { data.count = total; return data }
            if count < 0 { if errno == EINTR { continue }; throw WorkspaceAnchoredFileSystemError.unreadable }
            total += count
        }
        if maximum == nil {
            var overflow = [UInt8](repeating: 0, count: 64 * 1024)
            while case let count = try readOnce(descriptor, into: &overflow, count: overflow.count), count > 0 {
                data.append(contentsOf: overflow.prefix(count))
            }
        }
        return data
    }

    private static func readOnce(_ fd: Int32, into buffer: inout [UInt8], count: Int) throws -> Int {
        while true {
            try WorkspaceAnchoredFileSystem.checkCancellation()
            let got = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, count) }
            if got >= 0 { return got }
            if errno == EINTR { continue }
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
    }

    static func writeAllBytesRaw(_ data: Data, descriptor: Int32) -> Int32 {
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return 0 }
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                if written < 0 { if errno == EINTR { continue }; return -1 }
                guard written > 0 else { errno = EIO; return -1 }
                offset += written
            }
            return 0
        }
    }

    static func writeAllBytes(_ data: Data, descriptor: Int32, checkCancellation: Bool = true) throws {
        if !checkCancellation {
            guard writeAllBytesRaw(data, descriptor: descriptor) == 0 else {
                throw WorkspaceAnchoredFileSystem.writeFailure(errorNumber: errno, otherwise: .unreadable)
            }
            return
        }
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                try WorkspaceAnchoredFileSystem.checkCancellation()
                let written = Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                if written < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    throw WorkspaceAnchoredFileSystem.writeFailure(errorNumber: code, otherwise: .unreadable)
                }
                guard written > 0 else { throw WorkspaceAnchoredFileSystemError.unreadable }
                offset += written
            }
        }
    }

    static func readChunks(descriptor: Int32, visit: (UnsafeRawBufferPointer, Int) -> Bool) throws -> Int? {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var offset: off_t = 0
        while true {
            try WorkspaceAnchoredFileSystem.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { Darwin.pread(descriptor, $0.baseAddress, $0.count, offset) }
            if count == 0 { return Int(offset) }
            if count < 0 { if errno == EINTR { continue }; throw WorkspaceAnchoredFileSystemError.unreadable }
            let keepGoing = buffer.withUnsafeBytes {
                visit(UnsafeRawBufferPointer(rebasing: $0.prefix(count)), Int(offset))
            }
            if !keepGoing { return nil }
            offset += off_t(count)
        }
    }

    static func fileContentsMatch(descriptor: Int32, expected: UnsafeRawBufferPointer) throws -> Bool {
        let length = try readChunks(descriptor: descriptor) { chunk, offset in
            offset <= expected.count - chunk.count
                && memcmp(expected.baseAddress! + offset, chunk.baseAddress!, chunk.count) == 0
        }
        return length == expected.count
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
