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
        if !hooks.hasTestInstrumentation, (1 ... 1024 * 1024).contains(target) {
            return try readAllBytesFastPath(descriptor: descriptor, target: target, maximum: maximum)
        }
        var data = Data()
        if (1 ... 16 * 1024 * 1024).contains(target) { data.reserveCapacity(target) }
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

    private static func readAllBytesFastPath(
        descriptor: Int32,
        target: Int,
        maximum: Int?
    ) throws -> Data {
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
            try appendRemainingBytes(descriptor: descriptor, to: &data)
        }
        return data
    }

    private static func appendRemainingBytes(descriptor: Int32, to data: inout Data) throws {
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
