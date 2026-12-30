import Darwin
import Foundation
import MarkdownCore

public enum IOSRecoveryReason: String, Codable, Sendable {
    case externalConflict, backgroundDeadline, closeIncomplete, saveIndeterminate
}

public enum IOSRecoveryDiscardError: Error, Equatable { case missing, corrupt, contentNotConfirmed, newerLocalRevision }

public struct IOSRecoveryRecord: Codable, Sendable, Equatable {
    public let formatVersion: Int, recordID: UUID, operationID: UUID, documentID: UUID
    public let revisionVersion: Int, workspaceID: UUID, accessGeneration: UInt64, resourceID: Data?
    public let relativePathUTF8: Data, fileURLPath: String, source: String, baseline: String
    public let reason: IOSRecoveryReason

    public init(
        formatVersion: Int = 1, recordID: UUID, operationID: UUID, documentID: UUID, revisionVersion: Int,
        workspaceID: UUID, accessGeneration: UInt64, resourceID: Data?, relativePathUTF8: Data, fileURLPath: String,
        source: String, baseline: String, reason: IOSRecoveryReason
    ) {
        self.formatVersion = formatVersion; self.recordID = recordID; self.operationID = operationID
        self.documentID = documentID; self.revisionVersion = revisionVersion; self.workspaceID = workspaceID
        self.accessGeneration = accessGeneration; self.resourceID = resourceID; self.relativePathUTF8 = relativePathUTF8
        self.fileURLPath = fileURLPath; self.source = source; self.baseline = baseline; self.reason = reason
    }
}

public struct IOSRecoveryList: Sendable, Equatable {
    public var records: [IOSRecoveryRecord], corruptNames: [String]
    public init(records: [IOSRecoveryRecord], corruptNames: [String]) {
        self.records = records; self.corruptNames = corruptNames
    }
}

protocol IOSRecoveryPersisting: Sendable {
    func persist(_ record: RecoveryRec) async throws -> RecoveryRcpt
    func list() async -> IOSRecoveryList
    func load(_ recordID: UUID) async throws -> RecoveryRec
    func discard(recordID: UUID, persistedText: String, liveText: String, liveVersion: Int) async throws
    func discardSuperseded(recordID: UUID, documentID: UUID, newerVersion: Int) async throws
}

enum IOSDurableFile {
    @inline(__always)
    static func retryEINTR(_ call: () -> Int32) -> (code: Int32, err: Int32) {
        while true {
            let rc = call(); if rc >= 0 { return (rc, 0) }; let err = errno; if err != EINTR { return (rc, err) }
        }
    }

    @discardableResult
    private static func checkPOSIX(_ call: () -> Int32) throws -> Int32 {
        let res = retryEINTR(call); guard res.code >= 0 else { throw posixError(res.err) }; return res.code
    }

    static func existsNoFollow(_ url: URL) -> Bool {
        var stBuf = stat(); return lstat(url.path(percentEncoded: false), &stBuf) == 0
    }

    static func readBounded(_ url: URL, limit: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        return try handle.read(upToCount: limit == .max ? limit : max(limit, 0) + 1) ?? Data()
    }

    static func writeExclusive(_ data: Data, to url: URL, mode: mode_t = 0o644) throws {
        try withExclusiveFile(path: url.path(percentEncoded: false), mode: mode) { try writeAll(data, fd: $0) }
    }

    static func writeAtomically(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent(), dirPath = dir.path(percentEncoded: false)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(UUID().uuidString).tmp").path(percentEncoded: false)
        try withExclusiveFile(path: tmp, mode: 0o600) { fd in
            try writeAll(data, fd: fd); let bar = retryEINTR { fcntl(fd, F_BARRIERFSYNC) }
            if bar.code != 0 {
                guard bar.err == ENOTSUP || bar.err == EINVAL else { throw posixError(bar.err) }
                try checkPOSIX { fsync(fd) }
            }
            try checkPOSIX { rename(tmp, url.path(percentEncoded: false)) }
        }
        let dirFD = try checkPOSIX { Darwin.open(dirPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        defer { _ = Darwin.close(dirFD) }; try checkPOSIX { fsync(dirFD) }
    }

    static func storedEntryName(at path: String) throws -> String {
        var list = attrlist(); list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_NAME)
        var buf = [UInt8](repeating: 0, count: Int(MAXPATHLEN) + 64)
        let res = buf.withUnsafeMutableBytes { raw in
            retryEINTR { getattrlist(path, &list, raw.baseAddress, raw.count, UInt32(FSOPT_NOFOLLOW)) }
        }
        if res.code != 0 {
            throw (res.err == ENOENT || res.err == ENOTDIR) ? RecErr.missing as Error : DocErr.recoveryFailed
        }
        return try buf.withUnsafeBytes { raw in
            let u32 = MemoryLayout<UInt32>.size, hdr = u32 + MemoryLayout<attrreference_t>.size
            guard raw.count >= hdr else { throw RecErr.corrupt }
            let ref = raw.loadUnaligned(fromByteOffset: u32, as: attrreference_t.self)
            let off = u32 + Int(ref.attr_dataoffset), len = Int(ref.attr_length)
            guard off >= hdr, len > 0, off + len <= raw.count else { throw RecErr.corrupt }
            let sl = raw[off ..< (off + len)], bytes = sl.last == 0 ? sl.dropLast() : sl[...]
            guard let name = String(bytes: bytes, encoding: .utf8) else { throw RecErr.corrupt }; return name
        }
    }

    static func readNoFollow(at path: String) throws -> Data {
        let res = retryEINTR { Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard res.code >= 0 else {
            if res.err == ENOENT || res.err == ENOTDIR { throw RecErr.missing }
            throw res.err == ELOOP ? RecErr.corrupt as Error : DocErr.recoveryFailed
        }
        do { return try FileHandle(fileDescriptor: res.code, closeOnDealloc: true).readToEnd() ?? Data() } catch {
            throw DocErr.recoveryFailed
        }
    }

    static func writeAll(_ data: Data, fd: Int32) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }; var written = 0
            while written < raw.count {
                let count = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if count < 0 { if errno == EINTR { continue }; throw posixError(errno) }
                if count == 0 { throw POSIXError(.EIO) }; written += count
            }
        }
    }

    private static func withExclusiveFile(path: String, mode: mode_t, _ body: (Int32) throws -> Void) throws {
        let fd = try checkPOSIX { Darwin.open(path, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_WRONLY, mode) }
        var done = false; defer { _ = Darwin.close(fd); if !done { _ = Darwin.unlink(path) } }
        try body(fd); done = true
    }

    private static func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}

public actor IOSDocumentRecoveryStore: IOSRecoveryPersisting {
    public let directory: URL
    private let encoder = JSONEncoder(), decoder = JSONDecoder()

    public init(directory: URL) {
        self.directory = directory
    }

    public func persist(_ record: IOSRecoveryRecord) async throws -> IOSRecoveryReceipt {
        guard record.formatVersion == 1, let data = try? encoder.encode(record) else { throw DocErr.recoveryFailed }
        let url = fileURL(record.recordID)
        do { try IOSDurableFile.writeAtomically(data, to: url) } catch { throw DocErr.recoveryFailed }
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
        else { throw DocErr.recoveryFailed }
        let rev = IOSDocumentRevision(documentID: .init(rawValue: record.documentID), version: record.revisionVersion)
        return .init(operationID: record.operationID, revision: rev, recordID: record.recordID)
    }

    public func list() async -> IOSRecoveryList {
        let dirPath = directory.path(percentEncoded: false)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dirPath) else {
            return .init(records: [], corruptNames: FileManager.default.fileExists(atPath: dirPath)
                ? [directory.lastPathComponent] : [])
        }
        var records: [RecoveryRec] = [], corrupt: [String] = []
        for name in names where name.hasSuffix(".recovery.json") {
            if let rec = try? readRecord(directory.appendingPathComponent(name), expected: name) {
                records.append(rec)
            } else { corrupt.append(name) }
        }
        return .init(records: records, corruptNames: corrupt)
    }

    public func load(_ recordID: UUID) async throws -> IOSRecoveryRecord {
        let url = fileURL(recordID); return try readRecord(url, expected: url.lastPathComponent)
    }

    public func discard(recordID: UUID, persistedText: String, liveText: String, liveVersion: Int) async throws {
        try discardChecked(recordID) { rec in
            guard ExactText.matches(persistedText, rec.source) else { throw RecErr.contentNotConfirmed }
            guard liveVersion <= rec.revisionVersion || ExactText.matches(liveText, rec.source)
            else { throw RecErr.newerLocalRevision }
        }
    }

    public func discardSuperseded(recordID: UUID, documentID: UUID, newerVersion: Int) async throws {
        try discardChecked(recordID) { rec in
            guard rec.documentID == documentID, rec.revisionVersion < newerVersion
            else { throw RecErr.newerLocalRevision }
        }
    }

    private func discardChecked(_ recordID: UUID, _ verify: (RecoveryRec) throws -> Void) throws {
        let url = fileURL(recordID); try verify(readRecord(url, expected: url.lastPathComponent))
        do { try FileManager.default.removeItem(at: url) } catch { throw DocErr.recoveryFailed }
    }

    private func readRecord(_ url: URL, expected: String) throws -> RecoveryRec {
        let path = url.path(percentEncoded: false), storedName = try IOSDurableFile.storedEntryName(at: path)
        guard storedName.utf8.elementsEqual(expected.utf8) else { throw RecErr.corrupt }
        let data = try IOSDurableFile.readNoFollow(at: path)
        guard let rec = try? decoder.decode(RecoveryRec.self, from: data), rec.formatVersion == 1,
              fileURL(rec.recordID).lastPathComponent.utf8.elementsEqual(storedName.utf8) else { throw RecErr.corrupt }
        return rec
    }

    private func fileURL(_ id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString.lowercased()).recovery.json")
    }
}
