import CryptoKit
import Darwin
import Foundation
import Synchronization
import WorkspaceCore

/// Cancels an in-flight `NSFileCoordinator` and refuses to begin if already cancelled before dispatch.
final class IOSCoordinatorHandle: @unchecked Sendable {
    private struct State {
        var coordinator: NSFileCoordinator?
        var cancelled = false
    }

    private let state = Mutex(State())

    func begin() -> NSFileCoordinator? {
        state.withLock { cur in
            guard !cur.cancelled else { return nil }
            let coordinator = NSFileCoordinator()
            cur.coordinator = coordinator
            return coordinator
        }
    }

    func cancel() {
        state.withLock { cur -> NSFileCoordinator? in
            cur.cancelled = true
            return cur.coordinator
        }?.cancel()
    }
}

/// One continuation, resumed by the first of success, failure, deadline, or cancellation.
private final class IOSDeadlineRace<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, Error>?
        var claimed = false
        var early: Result<Value, Error>?
    }

    private let state = Mutex(State())

    func store(_ continuation: CheckedContinuation<Value, Error>) {
        let early: Result<Value, Error>? = state.withLock { cur in
            if cur.claimed, let result = cur.early { return result }
            cur.continuation = continuation
            return nil
        }
        if let early { continuation.resume(with: early) }
    }

    @discardableResult
    func claim(_ result: Result<Value, Error>) -> Bool {
        let (won, cont) = state.withLock { cur -> (Bool, CheckedContinuation<Value, Error>?) in
            guard !cur.claimed else { return (false, nil) }
            cur.claimed = true
            let waiting = cur.continuation
            cur.continuation = nil
            if waiting == nil { cur.early = result }
            return (true, waiting)
        }
        cont?.resume(with: result)
        return won
    }
}

enum IOSCoordinatedIOExecutor {
    private static let coordinationQueue = DispatchQueue(
        label: "app.plainsong.workspace-coordination", qos: .userInitiated, attributes: .concurrent
    )

    static func raceDrained<Value: Sendable>(
        timeoutNanoseconds: UInt64,
        onDrain: @escaping @Sendable (Result<Value, Error>) async -> Void,
        body: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let race = IOSDeadlineRace<Value>()
        let operation = Task { try await body() }
        let timeoutTask = Task {
            do { try await Task.sleep(nanoseconds: timeoutNanoseconds) } catch { return }
            guard race.claim(.failure(IOSDrainingCoordinationFailure(
                isCancellation: false, failure: .coordinationFailed
            ))) else { return }
            operation.cancel()
            await onDrain(operation.result)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.store(continuation)
                Task {
                    let result = await operation.result
                    timeoutTask.cancel()
                    _ = race.claim(result)
                }
            }
        } onCancel: {
            operation.cancel()
            timeoutTask.cancel()
            guard race.claim(.failure(IOSDrainingCoordinationFailure(
                isCancellation: true, failure: .unavailable
            ))) else { return }
            Task { await onDrain(operation.result) }
        }
    }

    static func coordinateReading<Value: Sendable>(
        url: URL, options: NSFileCoordinator.ReadingOptions, timeoutNanoseconds: UInt64,
        body: @escaping @Sendable (URL) throws -> Value
    ) async throws -> Value {
        try await execute(timeoutNanoseconds: timeoutNanoseconds) { coordinator in
            var err: NSError?
            var result: Result<Value, Error>?
            coordinator.coordinate(readingItemAt: url, options: options, error: &err) { readURL in
                result = Result { try body(readURL) }
            }
            return try unwrap(err, result)
        }
    }

    static func coordinateWriting(
        url: URL, options: NSFileCoordinator.WritingOptions, timeoutNanoseconds: UInt64,
        body: @escaping @Sendable (URL) throws -> Void
    ) async throws {
        try await execute(timeoutNanoseconds: timeoutNanoseconds) { coordinator in
            var err: NSError?
            var result: Result<Void, Error>?
            coordinator.coordinate(writingItemAt: url, options: options, error: &err) { writeURL in
                result = Result { try body(writeURL) }
            }
            try unwrap(err, result)
        }
    }

    private static func unwrap<Value>(_ err: NSError?, _ result: Result<Value, Error>?) throws -> Value {
        if let err { throw IOSWorkspaceFailureMapping.map(err) }
        guard let result else { throw IOSWorkspaceFailure.coordinationFailed }
        return try result.get()
    }

    private static func execute<Value: Sendable>(
        timeoutNanoseconds: UInt64, _ body: @escaping @Sendable (NSFileCoordinator) throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let handle = IOSCoordinatorHandle()
        let resumed = Mutex(false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timeout = Task {
                    do { try await Task.sleep(nanoseconds: timeoutNanoseconds) } catch { return }
                    handle.cancel()
                }
                coordinationQueue.async {
                    let result: Result<Value, Error> = handle.begin().map { coord in Result { try body(coord) } }
                        ?? .failure(CancellationError())
                    timeout.cancel()
                    if resumed.withLock({
                        let ok = !$0
                        $0 = true
                        return ok }) { continuation.resume(with: result) }
                }
            }
        } onCancel: { handle.cancel() }
    }
}

struct IOSSystemWorkspaceFilePort: IOSWorkspaceFilePort {
    private static let ownershipMagic: [UInt8] = [0x50, 0x53, 0x4F, 0x31]
    private static let resourceKeys: [URLResourceKey] = [
        .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .isWritableKey,
        .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
        .ubiquitousItemDownloadingErrorKey, .ubiquitousItemIsDownloadingKey,
    ]
    var timeoutNanoseconds: UInt64 = IOSWorkspaceAccessPorts.defaultTimeoutNanoseconds

    func metadata(url: URL, relativePath: String, root: URL) async throws -> IOSWorkspaceFileItem {
        try await IOSCoordinatedIOExecutor.coordinateReading(
            url: url, options: [.withoutChanges, .immediatelyAvailableMetadataOnly],
            timeoutNanoseconds: timeoutNanoseconds
        ) { readURL in
            let proven = try IOSWorkspaceRootAuthority.proveExisting(readURL, root: root)
            let logical = logicalFileURL(requested: url, relativePath: relativePath, root: root)
            var info = try item(logicalURL: logical, statURL: proven, relativePath: relativePath, provedURL: proven)
            if !IOSWorkspacePathAuthority.sameFile(url, root), try isSymbolicLink(readURL) { info.isSymlink = true }
            return info
        }
    }

    func list(url: URL, relativePath: String, root: URL) async throws -> [IOSWorkspaceFileItem] {
        try await list(url: url, relativePath: relativePath, root: root, resolvedRootPath: nil)
    }

    func list(
        url: URL, relativePath: String, root: URL, resolvedRootPath: String?
    ) async throws -> [IOSWorkspaceFileItem] {
        try await IOSCoordinatedIOExecutor.coordinateReading(
            url: url, options: [.withoutChanges, .immediatelyAvailableMetadataOnly],
            timeoutNanoseconds: timeoutNanoseconds
        ) { readURL in
            let proven = try resolvedRootPath.map { try IOSWorkspaceRootAuthority.proveExisting(readURL, rootReal: $0) }
                ?? IOSWorkspaceRootAuthority.proveExisting(readURL, root: root)
            return try FileManager.default.contentsOfDirectory(
                at: proven, includingPropertiesForKeys: Self.resourceKeys, options: []
            ).map { child in
                let spelling = IOSWorkspacePathAuthority.childSpelling(
                    parent: relativePath, name: child.lastPathComponent
                )
                let logical = IOSWorkspacePathAuthority.fileURL(
                    path: IOSWorkspacePathAuthority.joined(root: root, relativePath: spelling)
                )
                return try item(logicalURL: logical, statURL: child, relativePath: spelling, provedURL: child)
            }
        }
    }

    func readFile(
        url: URL, relativePath: String, maximumByteCount: Int, root: URL
    ) async throws -> IOSWorkspaceFilePayload {
        try await IOSCoordinatedIOExecutor.coordinateReading(
            url: url, options: [.withoutChanges], timeoutNanoseconds: timeoutNanoseconds
        ) { readURL in
            let proven = try IOSWorkspaceRootAuthority.proveExisting(readURL, root: root)
            if try isSymbolicLink(readURL) { throw IOSWorkspaceFailure.outsideGrant }
            let info = try item(logicalURL: url, statURL: proven, relativePath: relativePath, provedURL: proven)
            if info.isSymlink { throw IOSWorkspaceFailure.outsideGrant }
            if info.isDirectory { throw IOSWorkspaceFailure.invalidPath }
            // Availability does not refuse the read. The coordinated read already waited for the provider,
            // and iCloud also reports a download for a newer version while these bytes are readable.
            if let size = info.fileSize, size > maximumByteCount { throw IOSWorkspaceFailure.tooLarge }
            // The size above is a hint: it can be missing, and the file can grow before the read.
            let data = try Self.readBounded(proven, maximumByteCount: maximumByteCount)
            if data.count > maximumByteCount { throw IOSWorkspaceFailure.tooLarge }
            return IOSWorkspaceFilePayload(data: data, coordinatedURL: proven)
        }
    }

    func createFile(url: URL, relativePath: String, data: Data, root: URL) async throws -> IOSWorkspaceFileItem {
        if IOSDurableFile.existsNoFollow(url) { throw IOSWorkspaceFailure.alreadyExists }
        try await ensureParentDirectories(for: url, root: root)
        let ownershipBox = Mutex<Data?>(nil)
        try await IOSCoordinatedIOExecutor.coordinateWriting(
            url: url, options: [], timeoutNanoseconds: timeoutNanoseconds
        ) { coordinatedURL in
            let proven = try IOSWorkspaceRootAuthority.proveNewLeaf(coordinatedURL, root: root)
            do { try IOSDurableFile.writeExclusive(data, to: proven, mode: 0o644) } catch let err as POSIXError {
                throw Self.mapPOSIX(err.code.rawValue)
            }
            let identity = Self.ownershipIdentity(url: proven, data: data)
            ownershipBox.withLock { $0 = identity }
        }
        let ownership = ownershipBox.withLock { $0 }
        do {
            var created = try await metadata(url: url, relativePath: relativePath, root: root)
            created.providerIdentity = ownership
            return created
        } catch {
            let leaf = IOSPersistedLeaf(
                url: url, relativePath: relativePath, byteCount: data.count, providerIdentity: ownership, root: root
            )
            throw IOSFilePersistedButUnreadable(
                leaf: leaf, reason: (error as? IOSWorkspaceFailure) ?? IOSWorkspaceFailureMapping.map(error)
            )
        }
    }

    func removeIfOwned(url: URL, relativePath _: String, root: URL, providerIdentity: Data) async throws {
        guard let expected = Self.parseOwnershipIdentity(providerIdentity) else {
            throw IOSWorkspaceFailure.indeterminate
        }
        try await IOSCoordinatedIOExecutor.coordinateWriting(
            url: url, options: .forDeleting, timeoutNanoseconds: timeoutNanoseconds
        ) { coordinatedURL in
            if try isSymbolicLink(coordinatedURL) { throw IOSWorkspaceFailure.indeterminate }
            let proven = try IOSWorkspaceRootAuthority.proveExisting(coordinatedURL, root: root)
            let values = try proven.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .fileResourceIdentifierKey]
            )
            guard values.isSymbolicLink != true, values.isDirectory != true,
                  Self.resourceIdentifierBytes(from: values) == expected.resourceID,
                  expected.byteCount <= UInt64(Int.max),
                  values.fileSize.map({ UInt64(max($0, 0)) == expected.byteCount }) ?? true
            else { throw IOSWorkspaceFailure.indeterminate }
            let bytes = try Self.readBounded(proven, maximumByteCount: Int(expected.byteCount))
            guard UInt64(bytes.count) == expected.byteCount,
                  Data(SHA256.hash(data: bytes)) == expected.sha256
            else { throw IOSWorkspaceFailure.indeterminate }
            try FileManager.default.removeItem(at: proven)
        }
    }

    private func ensureParentDirectories(for fileURL: URL, root: URL) async throws {
        let resolvedRoot = IOSWorkspacePathAuthority.resolvedDirectory(root)
        var missing: [URL] = []
        var cursor = IOSWorkspacePathAuthority.fileURL(
            path: IOSWorkspacePathAuthority.pathWithoutTrailingSlash(fileURL.deletingLastPathComponent())
        )
        while !IOSWorkspacePathAuthority.sameFile(cursor, root), !IOSDurableFile.existsNoFollow(cursor) {
            guard IOSWorkspacePathAuthority.relativeSpelling(
                root: root, resolvedRoot: resolvedRoot, file: cursor
            ) != nil else { throw IOSWorkspaceFailure.outsideGrant }
            missing.append(cursor)
            let next = IOSWorkspacePathAuthority.fileURL(
                path: IOSWorkspacePathAuthority.pathWithoutTrailingSlash(cursor.deletingLastPathComponent())
            )
            if IOSWorkspacePathAuthority.sameFile(next, cursor) { throw IOSWorkspaceFailure.outsideGrant }
            cursor = next
        }
        for directory in missing.reversed() {
            try await IOSCoordinatedIOExecutor.coordinateWriting(
                url: directory, options: [], timeoutNanoseconds: timeoutNanoseconds
            ) { coordinatedDir in
                let provenDir = try IOSWorkspaceRootAuthority.proveNewLeaf(coordinatedDir, root: root)
                let path = provenDir.path(percentEncoded: false)
                let mk = IOSDurableFile.retryEINTR { mkdir(path, 0o755) }
                guard mk.code != 0 else { return }
                guard mk.err == EEXIST else { throw Self.mapPOSIX(mk.err) }
                var stBuf = stat()
                guard lstat(path, &stBuf) == 0, (stBuf.st_mode & S_IFMT) == S_IFDIR else {
                    throw IOSWorkspaceFailure.outsideGrant
                }
                _ = try IOSWorkspaceRootAuthority.proveExisting(provenDir, root: root)
            }
        }
    }

    private func isSymbolicLink(_ url: URL) throws -> Bool {
        try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true
    }

    private func logicalFileURL(requested: URL, relativePath: String, root: URL) -> URL {
        IOSWorkspacePathAuthority.sameFile(requested, root) || WorkspaceRelativePath(spelling: relativePath) == nil
            ? requested
            : IOSWorkspacePathAuthority.fileURL(
                path: IOSWorkspacePathAuthority.joined(root: root, relativePath: relativePath)
            )
    }

    private func item(
        logicalURL: URL, statURL: URL, relativePath: String, provedURL: URL
    ) throws -> IOSWorkspaceFileItem {
        let values = try statURL.resourceValues(forKeys: Set(Self.resourceKeys))
        let downloading = values.ubiquitousItemDownloadingStatus == .notDownloaded
            || values.ubiquitousItemIsDownloading == true
        let avail: IOSFileAvailability = values.ubiquitousItemDownloadingError != nil
            ? .offline : (downloading ? .downloading : .available(canWrite: values.isWritable ?? false))
        return IOSWorkspaceFileItem(
            relativePath: relativePath, url: logicalURL,
            isDirectory: values.isDirectory ?? false, isSymlink: values.isSymbolicLink ?? false,
            fileSize: values.fileSize, availability: avail, providerIdentity: nil, provedURL: provedURL
        )
    }

    private static func ownershipIdentity(url: URL, data: Data) -> Data? {
        guard let values = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]),
              let resourceID = resourceIdentifierBytes(from: values), !resourceID.isEmpty
        else { return nil }
        var out = Data(ownershipMagic)
        var countLE = UInt64(data.count).littleEndian
        withUnsafeBytes(of: &countLE) { out.append(contentsOf: $0) }
        out.append(contentsOf: SHA256.hash(data: data))
        var lenLE = UInt32(resourceID.count).littleEndian
        withUnsafeBytes(of: &lenLE) { out.append(contentsOf: $0) }
        out.append(resourceID)
        return out
    }

    private struct ParsedOwnership {
        let byteCount: UInt64
        let sha256: Data
        let resourceID: Data
    }

    private static func parseOwnershipIdentity(_ data: Data) -> ParsedOwnership? {
        guard data.count > 48, data.prefix(4).elementsEqual(ownershipMagic) else { return nil }
        let byteCount = data.withUnsafeBytes {
            UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self))
        }
        let resLen = data.withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 44, as: UInt32.self))
        }
        guard data.count == 48 + Int(resLen), resLen > 0 else { return nil }
        return ParsedOwnership(byteCount: byteCount, sha256: Data(data[12 ..< 44]), resourceID: Data(data[48...]))
    }

    private static func resourceIdentifierBytes(from values: URLResourceValues) -> Data? {
        guard let raw = values.fileResourceIdentifier else { return nil }
        return (raw as? Data) ?? (try? NSKeyedArchiver.archivedData(withRootObject: raw, requiringSecureCoding: true))
    }

    /// Reads at most one byte past the limit, so the caller can tell an oversized file apart.
    private static func readBounded(_ url: URL, maximumByteCount: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = maximumByteCount == .max ? maximumByteCount : max(maximumByteCount, 0) + 1
        return try handle.read(upToCount: limit) ?? Data()
    }

    private static func mapPOSIX(_ code: Int32) -> IOSWorkspaceFailure {
        switch code {
        case EEXIST, ELOOP: .alreadyExists
        case EACCES, EPERM: .permissionDenied
        case EROFS: .readOnly
        case ENOENT, ENOTDIR: .notFound
        default: .coordinationFailed
        }
    }
}
