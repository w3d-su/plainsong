import Darwin
import Foundation
import MarkdownCore

public enum IOSRecoveryReason: String, Codable, Sendable {
    case externalConflict, backgroundDeadline, closeIncomplete, saveIndeterminate
}

public struct IOSRecoveryRecord: Codable, Sendable, Equatable {
    public let formatVersion: Int
    public let recordID: UUID
    public let operationID: UUID
    public let documentID: UUID
    public let revisionVersion: Int
    public let workspaceID: UUID
    public let accessGeneration: UInt64
    public let resourceID: Data?
    public let relativePathUTF8: Data
    public let fileURLPath: String
    public let source: String
    public let baseline: String
    public let reason: IOSRecoveryReason

    public init(
        formatVersion: Int = 1, recordID: UUID, operationID: UUID, documentID: UUID,
        revisionVersion: Int, workspaceID: UUID, accessGeneration: UInt64, resourceID: Data?,
        relativePathUTF8: Data, fileURLPath: String, source: String, baseline: String,
        reason: IOSRecoveryReason
    ) {
        self.formatVersion = formatVersion
        self.recordID = recordID
        self.operationID = operationID
        self.documentID = documentID
        self.revisionVersion = revisionVersion
        self.workspaceID = workspaceID
        self.accessGeneration = accessGeneration
        self.resourceID = resourceID
        self.relativePathUTF8 = relativePathUTF8
        self.fileURLPath = fileURLPath
        self.source = source
        self.baseline = baseline
        self.reason = reason
    }
}

public struct IOSRecoveryList: Sendable, Equatable {
    public var records: [IOSRecoveryRecord]
    public var corruptNames: [String]

    public init(records: [IOSRecoveryRecord], corruptNames: [String]) {
        self.records = records
        self.corruptNames = corruptNames
    }
}

public enum IOSRecoveryDiscardError: Error, Equatable {
    case missing, corrupt, contentNotConfirmed, newerLocalRevision
}

protocol IOSRecoveryPersisting: Sendable {
    func persist(_ record: IOSRecoveryRecord) async throws -> IOSRecoveryReceipt
    func list() async -> IOSRecoveryList
    func load(_ recordID: UUID) async throws -> IOSRecoveryRecord
    func discard(recordID: UUID, persistedText: String, liveText: String, liveVersion: Int) async throws
    /// Removes a checkpoint of `documentID` once a revision newer than it is durable elsewhere.
    func discardSuperseded(recordID: UUID, documentID: UUID, newerVersion: Int) async throws
}

/// Shared EINTR-safe, O_NOFOLLOW POSIX helpers used by recovery, file port, and UIDocument create.
enum IOSDurableFile {
    @inline(__always)
    static func retryEINTR(_ call: () -> Int32) -> (code: Int32, err: Int32) {
        while true {
            let rc = call()
            if rc >= 0 { return (rc, 0) }
            let err = errno
            if err != EINTR { return (rc, err) }
        }
    }

    static func existsNoFollow(_ url: URL) -> Bool {
        var stBuf = stat()
        return lstat(url.path(percentEncoded: false), &stBuf) == 0
    }

    static func writeExclusive(_ data: Data, to url: URL, mode: mode_t = 0o644) throws {
        let path = url.path(percentEncoded: false)
        let openRes = retryEINTR { Darwin.open(path, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_WRONLY, mode) }
        guard openRes.code >= 0 else { throw posixError(openRes.err) }
        var done = false
        defer {
            _ = Darwin.close(openRes.code)
            if !done { _ = Darwin.unlink(path) }
        }
        try writeAll(data, fd: openRes.code)
        done = true
    }

    static func writeAtomically(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tempPath = directory.appendingPathComponent(".\(UUID().uuidString).tmp").path(percentEncoded: false)
        let openRes = retryEINTR { Darwin.open(tempPath, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_WRONLY, 0o600) }
        guard openRes.code >= 0 else { throw posixError(openRes.err) }
        var renamed = false
        defer {
            if !renamed { _ = Darwin.unlink(tempPath) }
            _ = Darwin.close(openRes.code)
        }
        try writeAll(data, fd: openRes.code)
        try barrierSync(fd: openRes.code)
        let destPath = url.path(percentEncoded: false)
        let renameRes = retryEINTR { rename(tempPath, destPath) }
        guard renameRes.code == 0 else { throw posixError(renameRes.err) }
        renamed = true
        let dirRes = retryEINTR {
            Darwin.open(directory.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard dirRes.code >= 0 else { throw posixError(dirRes.err) }
        defer { _ = Darwin.close(dirRes.code) }
        let syncRes = retryEINTR { fsync(dirRes.code) }
        guard syncRes.code == 0 else { throw posixError(syncRes.err) }
    }

    static func storedEntryName(at path: String) throws -> String {
        var list = attrlist()
        list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_NAME)
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) + 64)
        let res = buffer.withUnsafeMutableBytes { raw in
            retryEINTR { getattrlist(path, &list, raw.baseAddress, raw.count, UInt32(FSOPT_NOFOLLOW)) }
        }
        guard res.code == 0 else {
            if res.err == ENOENT || res.err == ENOTDIR { throw IOSRecoveryDiscardError.missing }
            throw IOSDocumentFailure.recoveryFailed
        }
        return try buffer.withUnsafeBytes { raw in
            let header = MemoryLayout<UInt32>.size + MemoryLayout<attrreference_t>.size
            guard raw.count >= header else { throw IOSRecoveryDiscardError.corrupt }
            let ref = raw.loadUnaligned(fromByteOffset: MemoryLayout<UInt32>.size, as: attrreference_t.self)
            let offset = MemoryLayout<UInt32>.size + Int(ref.attr_dataoffset)
            let length = Int(ref.attr_length)
            guard offset >= header, length > 0, offset + length <= raw.count else {
                throw IOSRecoveryDiscardError.corrupt
            }
            let slice = raw[offset ..< (offset + length)]
            guard let name = String(bytes: slice.last == 0 ? slice.dropLast() : slice[...], encoding: .utf8) else {
                throw IOSRecoveryDiscardError.corrupt
            }
            return name
        }
    }

    static func readNoFollow(at path: String) throws -> Data {
        let openRes = retryEINTR { Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard openRes.code >= 0 else {
            switch openRes.err {
            case ENOENT, ENOTDIR: throw IOSRecoveryDiscardError.missing
            case ELOOP: throw IOSRecoveryDiscardError.corrupt
            default: throw IOSDocumentFailure.recoveryFailed
            }
        }
        defer { _ = Darwin.close(openRes.code) }
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = chunk.withUnsafeMutableBytes { Darwin.read(openRes.code, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw IOSDocumentFailure.recoveryFailed
            }
            if count == 0 { return output }
            output.append(contentsOf: chunk[0 ..< count])
        }
    }

    static func writeAll(_ data: Data, fd: Int32) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let count = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw posixError(errno)
                }
                if count == 0 { throw POSIXError(.EIO) }
                written += count
            }
        }
    }

    private static func barrierSync(fd: Int32) throws {
        let barrier = retryEINTR { fcntl(fd, F_BARRIERFSYNC) }
        if barrier.code == 0 { return }
        guard barrier.err == ENOTSUP || barrier.err == EINVAL else { throw posixError(barrier.err) }
        let synced = retryEINTR { fsync(fd) }
        if synced.code != 0 { throw posixError(synced.err) }
    }

    private static func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}

public actor IOSDocumentRecoveryStore: IOSRecoveryPersisting {
    public let directory: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(directory: URL) {
        self.directory = directory
    }

    public func persist(_ record: IOSRecoveryRecord) async throws -> IOSRecoveryReceipt {
        guard record.formatVersion == 1, let data = try? encoder.encode(record) else {
            throw IOSDocumentFailure.recoveryFailed
        }
        let url = fileURL(recordID: record.recordID)
        do { try IOSDurableFile.writeAtomically(data, to: url) } catch { throw IOSDocumentFailure.recoveryFailed }
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            throw IOSDocumentFailure.recoveryFailed
        }
        return IOSRecoveryReceipt(
            operationID: record.operationID,
            revision: IOSDocumentRevision(
                documentID: IOSDocumentIdentity(rawValue: record.documentID), version: record.revisionVersion
            ),
            recordID: record.recordID
        )
    }

    public func list() async -> IOSRecoveryList {
        let dirPath = directory.path(percentEncoded: false)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dirPath) else {
            return FileManager.default.fileExists(atPath: dirPath)
                ? IOSRecoveryList(records: [], corruptNames: [directory.lastPathComponent])
                : IOSRecoveryList(records: [], corruptNames: [])
        }
        var records: [IOSRecoveryRecord] = []
        var corrupt: [String] = []
        for name in names where name.hasSuffix(".recovery.json") {
            if let record = try? readRecord(at: directory.appendingPathComponent(name), expectedName: name) {
                records.append(record)
            } else {
                corrupt.append(name)
            }
        }
        return IOSRecoveryList(records: records, corruptNames: corrupt)
    }

    public func load(_ recordID: UUID) async throws -> IOSRecoveryRecord {
        let url = fileURL(recordID: recordID)
        return try readRecord(at: url, expectedName: url.lastPathComponent)
    }

    public func discard(recordID: UUID, persistedText: String, liveText: String, liveVersion: Int) async throws {
        let url = fileURL(recordID: recordID)
        let record = try readRecord(at: url, expectedName: url.lastPathComponent)
        guard ExactSourceText.matches(persistedText, record.source) else {
            throw IOSRecoveryDiscardError.contentNotConfirmed
        }
        if liveVersion > record.revisionVersion, !ExactSourceText.matches(liveText, record.source) {
            throw IOSRecoveryDiscardError.newerLocalRevision
        }
        try remove(url)
    }

    public func discardSuperseded(recordID: UUID, documentID: UUID, newerVersion: Int) async throws {
        let url = fileURL(recordID: recordID)
        let record = try readRecord(at: url, expectedName: url.lastPathComponent)
        guard record.documentID == documentID, record.revisionVersion < newerVersion else {
            throw IOSRecoveryDiscardError.newerLocalRevision
        }
        try remove(url)
    }

    private func readRecord(at url: URL, expectedName: String) throws -> IOSRecoveryRecord {
        let path = url.path(percentEncoded: false)
        let storedName = try IOSDurableFile.storedEntryName(at: path)
        guard storedName.utf8.elementsEqual(expectedName.utf8) else { throw IOSRecoveryDiscardError.corrupt }
        let data = try IOSDurableFile.readNoFollow(at: path)
        guard let record = try? decoder.decode(IOSRecoveryRecord.self, from: data),
              record.formatVersion == 1,
              fileURL(recordID: record.recordID).lastPathComponent.utf8.elementsEqual(storedName.utf8)
        else { throw IOSRecoveryDiscardError.corrupt }
        return record
    }

    private func remove(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) } catch { throw IOSDocumentFailure.recoveryFailed }
    }

    private func fileURL(recordID: UUID) -> URL {
        directory.appendingPathComponent("\(recordID.uuidString.lowercased()).recovery.json")
    }
}
