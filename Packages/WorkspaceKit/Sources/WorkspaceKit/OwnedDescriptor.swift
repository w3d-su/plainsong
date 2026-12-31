import CryptoKit
import Darwin
import Foundation
import WorkspaceCore

private typealias AnchoredError = WorkspaceAnchoredFileSystemError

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
        guard let fd = OwnedFD(taking: Darwin.fcntl(rawValue, F_DUPFD_CLOEXEC, 0))
        else { throw AnchoredError.unreadable }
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
        for (index, byte) in digest.enumerated() {
            bytes[index * 2] = table[Int(byte >> 4)]
            bytes[index * 2 + 1] = table[Int(byte & 0x0F)]
        }
        return String(bytes: bytes, encoding: .utf8) ?? ""
    }

    static func digest(of data: Data) -> String {
        hexString(from: SHA256.hash(data: data))
    }

    static func digest(of buffer: UnsafeRawBufferPointer) -> String {
        var hasher = SHA256(); hasher.update(bufferPointer: buffer); return hexString(from: hasher.finalize())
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

    static func isRegularFile(_ st: stat) -> Bool {
        (st.st_mode & S_IFMT) == S_IFREG
    }

    static func isDirectory(_ st: stat) -> Bool {
        (st.st_mode & S_IFMT) == S_IFDIR
    }

    static func posixError(_ code: Int32 = errno) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    static func identity(from st: stat) -> WorkspaceFileSystemIdentity {
        .init(device: deviceID(st.st_dev), inode: UInt64(st.st_ino))
    }

    static func metadata(from st: stat) -> WorkspaceCoherentFileMetadata {
        .init(
            identity: identity(from: st), byteCount: Int64(st.st_size),
            modificationSeconds: Int64(st.st_mtimespec.tv_sec), modificationNanoseconds: Int64(st.st_mtimespec.tv_nsec),
            changeSeconds: Int64(st.st_ctimespec.tv_sec), changeNanoseconds: Int64(st.st_ctimespec.tv_nsec)
        )
    }

    static func fstat(_ fd: Int32) -> stat? {
        var st = stat(); return Darwin.fstat(fd, &st) == 0 ? st : nil
    }

    static func fstatat(_ dirFD: Int32, _ path: String, flags: Int32) -> stat? {
        var st = stat()
        return path.withCStringPreservingErrno { Darwin.fstatat(dirFD, $0, &st, flags) } == 0 ? st : nil
    }

    static func openat(_ dirFD: Int32, _ path: String, flags: Int32, mode: mode_t = 0) -> Int32 {
        path.withCStringPreservingErrno { mode == 0 ? Darwin.openat(dirFD, $0, flags) : Darwin.openat(
            dirFD,
            $0,
            flags,
            mode
        ) }
    }

    static func renameNoFollow(from srcFD: Int32, _ src: String, to dstFD: Int32, _ dst: String,
                               flags: UInt32) -> Int32
    {
        src.withCStringPreservingErrno { srcPtr in
            dst.withCStringPreservingErrno { dstPtr in
                Darwin.renameatx_np(srcFD, srcPtr, dstFD, dstPtr, flags | UInt32(RENAME_NOFOLLOW_ANY))
            }
        }
    }

    static func unlinkat(_ dirFD: Int32, _ name: String, flags: Int32 = 0) -> Int32 {
        name.withCStringPreservingErrno { Darwin.unlinkat(dirFD, $0, flags) }
    }

    static func syncDescriptor(_ fd: Int32) -> Int32 {
        while true {
            let res = Darwin.fsync(fd)
            if res < 0, errno == EINTR { continue }
            return res
        }
    }

    static func openError(parentFD: Int32, path: String, code: Int32) -> WorkspaceAnchoredFileSystemError {
        if let st = fstatat(parentFD, path, flags: AT_SYMLINK_NOFOLLOW), (st.st_mode & S_IFMT) == S_IFLNK {
            return .symbolicLink
        }
        switch code {
        case ENOENT, ENOTDIR: return .missing
        case ELOOP: return .symbolicLink
        default: return .unreadable
        }
    }

    static func pathLies(_ path: String, inside ancestor: String, caseSensitive: Bool = true,
                         strict: Bool = false) -> Bool
    {
        let pc = path.splitOnPathSeparator(omittingEmptySubsequences: true)
        let ac = ancestor.splitOnPathSeparator(omittingEmptySubsequences: true)
        guard strict ? pc.count > ac.count : pc.count >= ac.count else { return false }
        if caseSensitive { return zip(pc, ac).allSatisfy { $0.utf8.elementsEqual($1.utf8) } }
        func fold(_ comp: Substring) -> String {
            String(comp).precomposedStringWithCanonicalMapping
                .folding(options: [.caseInsensitive], locale: nil).precomposedStringWithCanonicalMapping
        }
        return zip(pc, ac).allSatisfy { fold($0).utf8.elementsEqual(fold($1).utf8) }
    }

    static func directoryEntries(_ fd: Int32, rewind: Bool = false, visit: (String) -> Bool) throws {
        let dupFD = Darwin.fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard dupFD >= 0, let dir = Darwin.fdopendir(dupFD) else {
            let code = errno
            if dupFD >= 0 { Darwin.close(dupFD) }
            throw posixError(code)
        }
        defer { Darwin.closedir(dir) }
        if rewind { Darwin.rewinddir(dir) }
        errno = 0
        while let entry = Darwin.readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if !visit(name) { return }
        }
        if errno != 0 { throw posixError() }
    }

    static func readAllBytes(
        descriptor fd: Int32, maximumByteCount: Int?, hintCapacity: Int = 0,
        hooks: WorkspaceAnchoredFileSystem.Hooks = .production
    ) throws -> Data {
        let maxBytes = maximumByteCount.map { max(0, $0) }
        let target = maxBytes.map { min(max(0, hintCapacity), $0) } ?? max(0, hintCapacity)
        if !hooks.hasTestInstrumentation, (1 ... 1024 * 1024).contains(target) {
            return try readFast(fd, target: target, maxBytes: maxBytes)
        }
        if !hooks.hasTestInstrumentation, (1024 * 1024 + 1 ... 64 * 1024 * 1024).contains(target) {
            return try readLargeMapped(fd, target: target, maxBytes: maxBytes)
        }
        var data = Data()
        if (1 ... 16 * 1024 * 1024).contains(target) { data.reserveCapacity(target) }
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        var chunkIndex = 0
        while maxBytes.map({ data.count < $0 }) ?? true {
            let req = maxBytes.map { min(buf.count, $0 - data.count) } ?? buf.count
            let count = try readOnce(fd, into: &buf, count: req)
            if count == 0 { return data }
            data.append(contentsOf: buf.prefix(count))
            hooks.emit(.readChunk(chunkIndex, req, count))
            chunkIndex += 1
        }
        try WorkspaceAnchoredFileSystem.checkCancellation()
        return data
    }

    private static func readFast(_ fd: Int32, target: Int, maxBytes: Int?) throws -> Data {
        let cap = maxBytes.map { min(target + 1, $0) } ?? (target + 1)
        var data = Data(count: cap)
        var total = 0
        while total < cap {
            try WorkspaceAnchoredFileSystem.checkCancellation()
            let got = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!.advanced(by: total), cap - total) }
            if got == 0 { data.count = total; return data }
            if got < 0 { if errno == EINTR { continue }; throw AnchoredError.unreadable }
            total += got
        }
        if maxBytes == nil {
            var overflow = [UInt8](repeating: 0, count: 64 * 1024)
            while case let got = try readOnce(fd, into: &overflow, count: overflow.count), got > 0 {
                data.append(contentsOf: overflow.prefix(got))
            }
        }
        return data
    }

    private static func readLargeMapped(_ fd: Int32, target: Int, maxBytes: Int?) throws -> Data {
        let cap = maxBytes.map { min(target + 1, $0) } ?? (target + 1)
        let raw = Darwin.mmap(nil, cap, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        guard raw != MAP_FAILED, let base = raw else { return try readFast(fd, target: target, maxBytes: maxBytes) }
        var total = 0
        do {
            while total < cap {
                try WorkspaceAnchoredFileSystem.checkCancellation()
                let got = Darwin.read(fd, base.advanced(by: total), cap - total)
                if got == 0 {
                    return Data(bytesNoCopy: base, count: total, deallocator: .custom { ptr, _ in
                        _ = Darwin.munmap(ptr, cap)
                    })
                }
                if got < 0 { if errno == EINTR { continue }; throw AnchoredError.unreadable }
                total += got
            }
            var data = Data(bytes: base, count: total)
            _ = Darwin.munmap(base, cap)
            if maxBytes == nil {
                var overflow = [UInt8](repeating: 0, count: 64 * 1024)
                while case let got = try readOnce(fd, into: &overflow, count: overflow.count), got > 0 {
                    data.append(contentsOf: overflow.prefix(got))
                }
            }
            return data
        } catch {
            _ = Darwin.munmap(base, cap)
            throw error
        }
    }

    private static func readOnce(_ fd: Int32, into buf: inout [UInt8], count: Int) throws -> Int {
        while true {
            try WorkspaceAnchoredFileSystem.checkCancellation()
            let got = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, count) }
            if got >= 0 { return got }
            if errno == EINTR { continue }
            throw AnchoredError.unreadable
        }
    }

    static func writeAllBytesRaw(_ data: Data, descriptor fd: Int32) -> Int32 {
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return 0 }
            var offset = 0
            while offset < bytes.count {
                let got = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                if got < 0 { if errno == EINTR { continue }; return -1 }
                guard got > 0 else { errno = EIO; return -1 }
                offset += got
            }
            return 0
        }
    }

    static func writeAllBytes(_ data: Data, descriptor fd: Int32, checkCancellation: Bool = true) throws {
        try data.withUnsafeBytes { try writeAllBytes($0, descriptor: fd, checkCancellation: checkCancellation) }
    }

    static func writeAllBytes(
        _ bytes: UnsafeRawBufferPointer, descriptor fd: Int32, checkCancellation: Bool = true
    ) throws {
        guard let base = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            if checkCancellation { try WorkspaceAnchoredFileSystem.checkCancellation() }
            let got = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
            if got < 0 {
                let code = errno
                if code == EINTR { continue }
                throw WorkspaceAnchoredFileSystem.writeFailure(errorNumber: code, otherwise: .unreadable)
            }
            guard got > 0 else { throw AnchoredError.unreadable }
            offset += got
        }
    }

    static func readChunks(descriptor fd: Int32, visit: (UnsafeRawBufferPointer, Int) -> Bool) throws -> Int? {
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        var offset: off_t = 0
        while true {
            try WorkspaceAnchoredFileSystem.checkCancellation()
            let got = buf.withUnsafeMutableBytes { Darwin.pread(fd, $0.baseAddress, $0.count, offset) }
            if got == 0 { return Int(offset) }
            if got < 0 { if errno == EINTR { continue }; throw AnchoredError.unreadable }
            let cont = buf.withUnsafeBytes { visit(UnsafeRawBufferPointer(rebasing: $0.prefix(got)), Int(offset)) }
            if !cont { return nil }
            offset += off_t(got)
        }
    }

    static func fileContentsMatch(descriptor fd: Int32, expected: UnsafeRawBufferPointer) throws -> Bool {
        let len = try readChunks(descriptor: fd) { chunk, offset in
            offset <= expected.count - chunk.count && memcmp(
                expected.baseAddress! + offset,
                chunk.baseAddress!,
                chunk.count
            ) == 0
        }
        return len == expected.count
    }
}

extension String {
    /// Restores the `errno` that `body` left so temporary UTF-8 buffer teardown cannot clobber it.
    func withCStringPreservingErrno<Result>(_ body: (UnsafePointer<CChar>) throws -> Result) rethrows -> Result {
        var bodyErrno = errno
        defer { errno = bodyErrno }
        return try withCString { ptr in defer { bodyErrno = errno }; return try body(ptr) }
    }
}
