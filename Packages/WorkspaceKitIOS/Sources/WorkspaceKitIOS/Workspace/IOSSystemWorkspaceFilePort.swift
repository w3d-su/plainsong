import CryptoKit
import Darwin
import Foundation
import Synchronization
import WorkspaceCore

final class IOSCoordinatorHandle: @unchecked Sendable {
    private struct State { var coordinator: NSFileCoordinator?, cancelled = false }
    private let state = Mutex(State())

    func begin() -> NSFileCoordinator? {
        state.withLock { cur in
            guard !cur.cancelled else { return nil }
            let coord = NSFileCoordinator(); cur.coordinator = coord; return coord
        }
    }

    func cancel() {
        state.withLock { cur -> NSFileCoordinator? in cur.cancelled = true; return cur.coordinator }?.cancel()
    }
}

final class IOSDeadlineRace<Value: Sendable>: Sendable {
    private struct State { var cont: CheckedContinuation<Value, Error>?, claimed = false, early: Result<Value, Error>? }
    private let state = Mutex(State())

    func store(_ cont: CheckedContinuation<Value, Error>) {
        if let early = state.withLock({ cur -> Result<Value, Error>? in
            if cur.claimed, let res = cur.early { return res }; cur.cont = cont; return nil
        }) { cont.resume(with: early) }
    }

    @discardableResult
    func claim(_ result: Result<Value, Error>) -> Bool {
        let (won, cont) = state.withLock { cur -> (Bool, CheckedContinuation<Value, Error>?) in
            guard !cur.claimed else { return (false, nil) }
            cur.claimed = true; let waiting = cur.cont; cur.cont = nil
            if waiting == nil { cur.early = result }; return (true, waiting)
        }
        cont?.resume(with: result); return won
    }
}

enum IOSCoordinatedIOExecutor {
    private static let queue = DispatchQueue(label: "app.plainsong.workspace-coordination",
                                             qos: .userInitiated, attributes: .concurrent)

    static func raceDrained<V: Sendable>(
        timeoutNanoseconds: UInt64, onDrain: @escaping @Sendable (Result<V, Error>) async -> Void,
        body: @escaping @Sendable () async throws -> V
    ) async throws -> V {
        let race = IOSDeadlineRace<V>(), op = Task { try await body() }
        let timer = Task {
            do { try await Task.sleep(nanoseconds: timeoutNanoseconds) } catch { return }
            guard race.claim(.failure(IOSDrainingCoordinationFailure(isCancellation: false))) else { return }
            op.cancel(); await onDrain(op.result)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                race.store(cont); Task { let res = await op.result; timer.cancel(); _ = race.claim(res) }
            }
        } onCancel: {
            op.cancel(); timer.cancel()
            guard race.claim(.failure(IOSDrainingCoordinationFailure(isCancellation: true))) else { return }
            Task { await onDrain(op.result) }
        }
    }

    static func coordinate<V: Sendable>(
        url: URL, read: NSFileCoordinator.ReadingOptions = [], write: NSFileCoordinator.WritingOptions? = nil,
        timeout: UInt64, body: @escaping @Sendable (URL) throws -> V
    ) async throws -> V {
        try Task.checkCancellation(); let handle = IOSCoordinatorHandle(), resumed = Mutex(false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let timer = Task { do { try await Task.sleep(nanoseconds: timeout) } catch { return }; handle.cancel() }
                queue.async {
                    let result: Result<V, Error> = handle.begin().map { coord in
                        Result {
                            var err: NSError?, inner: Result<V, Error>?
                            let run: (URL) -> Void = { coordURL in inner = Result { try body(coordURL) } }
                            if let write {
                                coord.coordinate(writingItemAt: url, options: write, error: &err, byAccessor: run)
                            } else { coord.coordinate(readingItemAt: url, options: read, error: &err, byAccessor: run) }
                            if let err { throw FailMap.map(err) }
                            guard let inner else { throw WSErr.coordinationFailed }; return try inner.get()
                        }
                    } ?? .failure(CancellationError())
                    timer.cancel()
                    if resumed.withLock({ let ok = !$0; $0 = true; return ok }) { cont.resume(with: result) }
                }
            }
        } onCancel: { handle.cancel() }
    }
}

struct IOSSystemWorkspaceFilePort: IOSWorkspaceFilePort {
    private static let ownershipMagic: [UInt8] = [0x50, 0x53, 0x4F, 0x31]
    private static let resourceKeys: [URLResourceKey] = [
        .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .isWritableKey, .isUbiquitousItemKey,
        .ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey, .ubiquitousItemIsDownloadingKey,
    ]
    var timeoutNanoseconds: UInt64 = IOSWorkspaceAccessPorts.defaultTimeoutNanoseconds

    func metadata(url: URL, relativePath: String, root: URL) async throws -> FileItem {
        let opts: NSFileCoordinator.ReadingOptions = [.withoutChanges, .immediatelyAvailableMetadataOnly]
        return try await CoordIO.coordinate(url: url, read: opts, timeout: timeoutNanoseconds) { readURL in
            let proven = try RootAuth.proveExisting(readURL, root: root), sameRoot = PathAuth.sameFile(url, root)
            let logical = (sameRoot || WorkspaceRelativePath(spelling: relativePath) == nil)
                ? url : PathAuth.childURL(root: root, relative: relativePath)
            var info = try item(logical: logical, statURL: proven, rel: relativePath, proved: proven)
            if !sameRoot, try Self.isSym(readURL) { info.isSymlink = true }; return info
        }
    }

    func list(url: URL, relativePath: String, root: URL) async throws -> [FileItem] {
        try await list(url: url, relativePath: relativePath, root: root, resolvedRootPath: nil)
    }

    func list(url: URL, relativePath: String, root: URL, resolvedRootPath: String?) async throws -> [FileItem] {
        let opts: NSFileCoordinator.ReadingOptions = [.withoutChanges, .immediatelyAvailableMetadataOnly]
        return try await CoordIO.coordinate(url: url, read: opts, timeout: timeoutNanoseconds) { readURL in
            let proven = try RootAuth.proveExisting(readURL, root: root, rootReal: resolvedRootPath)
            let children = try FileManager.default.contentsOfDirectory(at: proven,
                                                                       includingPropertiesForKeys: Self.resourceKeys)
            return try children.map { child in
                let name = child.lastPathComponent, rel = relativePath.isEmpty ? name : "\(relativePath)/\(name)"
                return try item(logical: PathAuth.childURL(root: root, relative: rel),
                                statURL: child, rel: rel, proved: child)
            }
        }
    }

    func readFile(
        url: URL, relativePath: String, maximumByteCount: Int, root: URL
    ) async throws -> IOSWorkspaceFilePayload {
        try await CoordIO.coordinate(url: url, read: [.withoutChanges], timeout: timeoutNanoseconds) { readURL in
            let proven = try RootAuth.proveExisting(readURL, root: root)
            if try Self.isSym(readURL) { throw WSErr.outsideGrant }
            let info = try item(logical: url, statURL: proven, rel: relativePath, proved: proven)
            if info.isSymlink { throw WSErr.outsideGrant }; if info.isDirectory { throw WSErr.invalidPath }
            if info.availability == .downloading { throw WSErr.downloading }
            if info.availability == .offline { throw WSErr.offline }
            if let size = info.fileSize, size > maximumByteCount { throw WSErr.tooLarge }
            let data = try IOSDurableFile.readBounded(proven, limit: maximumByteCount)
            if data.count > maximumByteCount { throw WSErr.tooLarge }
            return .init(data: data, coordinatedURL: proven)
        }
    }

    func createFile(url: URL, relativePath: String, data: Data, root: URL) async throws -> FileItem {
        if IOSDurableFile.existsNoFollow(url) { throw WSErr.alreadyExists }
        try await ensureParentDirectories(for: url, root: root); let ownershipBox = Mutex<Data?>(nil)
        try await CoordIO.coordinate(url: url, write: [], timeout: timeoutNanoseconds) { coordURL in
            let proven = try RootAuth.proveNewLeaf(coordURL, root: root)
            do { try IOSDurableFile.writeExclusive(data, to: proven, mode: 0o644) } catch let err as POSIXError {
                throw FailMap.mapPOSIX(err.code.rawValue, eloopAsExists: true)
            }
            ownershipBox.withLock { $0 = Self.ownershipIdentity(url: proven, data: data) }
        }
        let ownership = ownershipBox.withLock { $0 }
        do {
            var created = try await metadata(url: url, relativePath: relativePath, root: root)
            created.providerIdentity = ownership; return created
        } catch {
            let leaf = IOSPersistedLeaf(url: url, relativePath: relativePath, byteCount: data.count,
                                        providerIdentity: ownership, root: root)
            throw IOSFilePersistedButUnreadable(leaf: leaf, reason: FailMap.map(error))
        }
    }

    func removeIfOwned(url: URL, relativePath _: String, root: URL, providerIdentity id: Data) async throws {
        guard id.count > 48, id.prefix(4).elementsEqual(Self.ownershipMagic) else { throw WSErr.indeterminate }
        let (byteCount, resLen) = id.withUnsafeBytes {
            (UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self)),
             UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 44, as: UInt32.self)))
        }
        guard id.count == 48 + Int(resLen), resLen > 0, byteCount <= UInt64(Int.max) else { throw WSErr.indeterminate }
        let expectedSHA = Data(id[12 ..< 44]), expectedID = Data(id[48...])
        try await CoordIO.coordinate(url: url, write: .forDeleting, timeout: timeoutNanoseconds) { coordURL in
            if try Self.isSym(coordURL) { throw WSErr.indeterminate }
            let proven = try RootAuth.proveExisting(coordURL, root: root)
            let vals = try proven.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey,
                                                           .fileSizeKey, .fileResourceIdentifierKey])
            guard vals.isSymbolicLink != true, vals.isDirectory != true, Self.resourceIDBytes(vals) == expectedID,
                  vals.fileSize.map({ UInt64(max($0, 0)) == byteCount }) ?? true else { throw WSErr.indeterminate }
            let bytes = try IOSDurableFile.readBounded(proven, limit: Int(byteCount))
            guard UInt64(bytes.count) == byteCount, Data(SHA256.hash(data: bytes)) == expectedSHA
            else { throw WSErr.indeterminate }
            try FileManager.default.removeItem(at: proven)
        }
    }

    private func ensureParentDirectories(for fileURL: URL, root: URL) async throws {
        let resolvedRoot = PathAuth.resolvedDirectory(root); var missing: [URL] = []
        var cur = PathAuth.fileURL(path: PathAuth.pathWithoutTrailingSlash(fileURL.deletingLastPathComponent()))
        while !PathAuth.sameFile(cur, root), !IOSDurableFile.existsNoFollow(cur) {
            guard PathAuth.relativeSpelling(root: root, resolvedRoot: resolvedRoot, file: cur) != nil
            else { throw WSErr.outsideGrant }
            missing.append(cur)
            let next = PathAuth.fileURL(path: PathAuth.pathWithoutTrailingSlash(cur.deletingLastPathComponent()))
            if PathAuth.sameFile(next, cur) { throw WSErr.outsideGrant }; cur = next
        }
        for dir in missing.reversed() {
            try await CoordIO.coordinate(url: dir, write: [], timeout: timeoutNanoseconds) { coordDir in
                let proven = try RootAuth.proveNewLeaf(coordDir, root: root)
                let path = proven.path(percentEncoded: false), mk = IOSDurableFile.retryEINTR { mkdir(path, 0o755) }
                guard mk.code != 0 else { return }
                guard mk.err == EEXIST else { throw FailMap.mapPOSIX(mk.err, eloopAsExists: true) }
                var stBuf = stat()
                guard lstat(path, &stBuf) == 0, (stBuf.st_mode & S_IFMT) == S_IFDIR else { throw WSErr.outsideGrant }
                _ = try RootAuth.proveExisting(proven, root: root)
            }
        }
    }

    private func item(logical: URL, statURL: URL, rel: String, proved: URL) throws -> FileItem {
        let vals = try statURL.resourceValues(forKeys: Set(Self.resourceKeys))
        let dl = vals.ubiquitousItemDownloadingStatus == .notDownloaded || vals.ubiquitousItemIsDownloading == true
        let avail: IOSFileAvailability = vals.ubiquitousItemDownloadingError != nil
            ? .offline : (dl ? .downloading : .available(canWrite: vals.isWritable ?? false))
        return .init(relativePath: rel, url: logical, isDirectory: vals.isDirectory ?? false,
                     isSymlink: vals.isSymbolicLink ?? false, fileSize: vals.fileSize,
                     availability: avail, providerIdentity: nil, provedURL: proved)
    }

    private static func isSym(_ url: URL) throws -> Bool {
        try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true
    }

    private static func ownershipIdentity(url: URL, data: Data) -> Data? {
        guard let vals = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]),
              let resID = resourceIDBytes(vals), !resID.isEmpty else { return nil }
        var out = Data(ownershipMagic), countLE = UInt64(data.count).littleEndian
        var lenLE = UInt32(resID.count).littleEndian
        withUnsafeBytes(of: &countLE) { out.append(contentsOf: $0) }; out.append(contentsOf: SHA256.hash(data: data))
        withUnsafeBytes(of: &lenLE) { out.append(contentsOf: $0) }; out.append(resID); return out
    }

    private static func resourceIDBytes(_ vals: URLResourceValues) -> Data? {
        vals.fileResourceIdentifier.flatMap {
            ($0 as? Data) ?? (try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true))
        }
    }
}
