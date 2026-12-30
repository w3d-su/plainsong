import Foundation
import MarkdownCore
import Synchronization
import WorkspaceCore

typealias PathAuth = IOSWorkspacePathAuthority; typealias WSErr = IOSWorkspaceFailure
typealias DocErr = IOSDocumentFailure; typealias FailMap = IOSWorkspaceFailureMapping
typealias RootAuth = IOSWorkspaceRootAuthority; typealias CoordIO = IOSCoordinatedIOExecutor
typealias StageErr = IOSAssetStageFailure; typealias RecErr = IOSRecoveryDiscardError
typealias ScopeRec = IOSWorkspaceScopeRecord; typealias DocEntry = IOSDocumentEntry
typealias Lease = any IOSWorkspaceAccessLease; typealias FileItem = IOSWorkspaceFileItem
typealias SaveOp = IOSDocumentSaveOperation; typealias SaveAck = IOSSaveAcknowledgement
typealias DocHandle = IOSDocumentHandle; typealias DocID = IOSDocumentIdentity; typealias WSGrant = IOSWorkspaceGrant
typealias WSID = IOSWorkspaceIdentity; typealias FileLoc = IOSFileLocation; typealias RecoveryRec = IOSRecoveryRecord
typealias RecoveryRcpt = IOSRecoveryReceipt; typealias StagedAsset = IOSStagedImageAsset
typealias AssetReq = IOSImageAssetRequest; typealias FlushOut = IOSDocumentFlushOutcome
typealias CloseOut = IOSDocumentCloseOutcome; typealias ReloadProp = IOSDocumentReloadProposal
typealias CloudVer = IOSCloudFileVersion; typealias RecentRec = IOSStoredRecentWorkspace
typealias Adm = IOSDetachedAdmission; typealias Ticket = IOSOperationTicket; typealias ExactText = ExactSourceText

enum IOSAccessProvenance: Sendable { case userSelection, bookmarkRestore, appContainer }
enum IOSScopeAdmission: Equatable, Sendable { case started, reachableWithoutNewScope, denied }
struct IOSWorkspaceFilePayload: Sendable { var data: Data, coordinatedURL: URL }
struct IOSFilePersistedButUnreadable: Error, Sendable { var leaf: IOSPersistedLeaf, reason: WSErr }
public enum IOSRecentWorkspaceStatus: String, Codable, Sendable { case available, needsReselection }
struct IOSDrainingCoordinationFailure: Error { var isCancellation: Bool }
struct IOSOperationTicket: Sendable { var wid: WSID; var gen: UInt64; var tok: UUID; var opID: UUID; var reqID: UUID? }
struct IOSUnpublishedLeaf: Error,
    Sendable { var op: UUID; var wid: WSID; var gen: UInt64; var leaf: IOSPersistedLeaf; var why: WSErr }

struct IOSBookmarkResolution: Sendable {
    var url: URL?; var isStale: Bool; var failure: WSErr?
    static func resolved(_ url: URL, isStale: Bool) -> Self {
        Self(url: url, isStale: isStale, failure: nil)
    }
}

struct IOSWorkspaceFileItem: Sendable {
    var relativePath: String; var url: URL; var isDirectory: Bool; var isSymlink: Bool
    var fileSize: Int?; var availability: IOSFileAvailability; var providerIdentity: Data?; var provedURL: URL?
}

struct IOSPersistedLeaf: Sendable {
    var url: URL; var relativePath: String; var byteCount: Int; var providerIdentity: Data?; var root: URL
}

struct IOSDetachedAdmission: Sendable {
    var ticket: Ticket; var files: any IOSWorkspaceFilePort; var timeout: UInt64; var hidden: Bool
    var scope: IOSWorkspaceScope; var rootURL: URL; var rootReal: String?; var name: String
    var prevIDs: [WorkspacePathByteKey: UUID]
}

struct IOSOwnedAssetRecord: Sendable {
    var op: UUID; var tok: UUID; var rel: String; var url: URL; var root: URL; var id: Data?; var size: Int
    var committed = false; var removed = false
}

enum IOSExternalWorkspaceNotice: Sendable {
    case rootChanged, rootDeleted, rootMoved, offlineRoot
    case changed(relativePath: String), deleted(relativePath: String)
    case moved(from: String, to: String), availability(relativePath: String, IOSFileAvailability)

    var kindAndPath: (Int, WorkspacePathByteKey?) {
        switch self {
        case .rootDeleted: (0, nil)
        case .rootMoved: (1, nil)
        case .offlineRoot: (2, nil)
        case .rootChanged: (3, nil)
        case let .changed(rel), let .deleted(rel), let .availability(rel, _), let .moved(rel, _): (4, .init(rel))
        }
    }
}

struct IOSQueuedWorkspaceNotice: Sendable {
    struct Key: Hashable, Sendable {
        let wid: WSID, gen: UInt64, tok: UUID, kind: Int, path: WorkspacePathByteKey?
    }

    var workspaceID: WSID, generation: UInt64, rootToken: UUID, notice: IOSExternalWorkspaceNotice
    var key: Key {
        let (kind, path) = notice.kindAndPath
        return .init(wid: workspaceID, gen: generation, tok: rootToken, kind: kind, path: path)
    }
}

public struct IOSRecentWorkspaceItem: Equatable, Sendable {
    public let recordID: UUID, displayName: String, scope: IOSWorkspaceScope
    public let openedAt: Date, providerIdentity: Data?, status: IOSRecentWorkspaceStatus

    public init(
        recordID: UUID, displayName: String, scope: IOSWorkspaceScope,
        openedAt: Date, providerIdentity: Data?, status: IOSRecentWorkspaceStatus
    ) {
        self.recordID = recordID; self.displayName = displayName; self.scope = scope
        self.openedAt = openedAt; self.providerIdentity = providerIdentity; self.status = status
    }
}

struct IOSStoredRecentWorkspace: Codable, Equatable, Sendable {
    var recordID: UUID; var displayName: String; var scope: IOSWorkspaceScope; var openedAt: Date
    var providerIdentity: Data?; var status: IOSRecentWorkspaceStatus; var bookmark: Data; var metadataPath: Data?
}

protocol IOSSecurityScopePort: Sendable {
    func begin(url: URL, provenance: IOSAccessProvenance) -> IOSScopeAdmission; func end(url: URL)
}

protocol IOSBookmarkPort: Sendable {
    func bookmark(for url: URL) throws -> Data; func resolve(_ bookmark: Data) throws -> IOSBookmarkResolution
}

protocol IOSProviderIdentityPort: Sendable { func identity(for url: URL, relativePath: String) -> Data? }
protocol IOSRecentWorkspaceStoring: Sendable { func load() -> [RecentRec]; func save(_ items: [RecentRec]) }
protocol IOSWorkspaceChangeWatching: Sendable {
    func start(root: URL, identity: WSID, sink: @escaping @Sendable (IOSExternalWorkspaceNotice) -> Void)
    func stop(identity: WSID)
}

protocol IOSWorkspaceFilePort: Sendable {
    func metadata(url: URL, relativePath: String, root: URL) async throws -> FileItem
    func list(url: URL, relativePath: String, root: URL) async throws -> [FileItem]
    func readFile(url: URL, relativePath: String, maximumByteCount: Int, root: URL) async throws
        -> IOSWorkspaceFilePayload
    func createFile(url: URL, relativePath: String, data: Data, root: URL) async throws -> FileItem
    func removeIfOwned(url: URL, relativePath: String, root: URL, providerIdentity: Data) async throws
}

extension IOSWorkspaceFilePort {
    func list(url: URL, relativePath: String, root: URL, resolvedRootPath _: String?) async throws -> [FileItem] {
        try await list(url: url, relativePath: relativePath, root: root)
    }
}

struct IOSWorkspaceAccessPorts: Sendable {
    var scope: any IOSSecurityScopePort, bookmarks: any IOSBookmarkPort, identity: any IOSProviderIdentityPort
    var files: any IOSWorkspaceFilePort, recents: any IOSRecentWorkspaceStoring, watcher: any IOSWorkspaceChangeWatching
    var clock: @Sendable () -> Date, coordinationTimeoutNanoseconds: UInt64
    var watcherDebounceNanoseconds: UInt64 = 300_000_000, watcherMaxDelayNanoseconds: UInt64 = 2_000_000_000
    static let defaultTimeoutNanoseconds: UInt64 = 5_000_000_000
}

@MainActor
final class IOSWorkspaceScopeRecord {
    let workspaceID: WSID, rootURL: URL, resolvedRootURL: URL, scope: IOSWorkspaceScope, rootToken: UUID
    let displayName: String
    var generation: UInt64, providerIdentity: Data?, consumerCount = 0, operationCount = 0
    var mustStop = false, stopped = false, revoked = false, latestSnapshot: IOSWorkspaceSnapshot?
    var expansion: WorkspaceExpansionState?, latestRequestID: UUID?, bookmark: Data?, recentRecordID: UUID?
    var firstPendingRefreshAt: ContinuousClock.Instant?, activeRefreshTask: Task<Void, Never>?
    var refreshDebounceTask: Task<Void, Never>?

    init(_ id: WSID, _ root: URL, _ resolved: URL, _ scope: IOSWorkspaceScope,
         _ tok: UUID, _ name: String, _ gen: UInt64)
    {
        workspaceID = id; rootURL = root; resolvedRootURL = resolved
        self.scope = scope; rootToken = tok; displayName = name; generation = gen
    }

    var grant: WSGrant {
        .init(workspaceID: workspaceID, rootURL: rootURL, accessGeneration: generation, scope: scope)
    }

    func cancelRefreshes() {
        activeRefreshTask?.cancel(); activeRefreshTask = nil
        refreshDebounceTask?.cancel(); refreshDebounceTask = nil; firstPendingRefreshAt = nil
    }
}

@MainActor
final class IOSObservationBag<Event> {
    private final class Token: IOSObservation {
        var onCancel: (@MainActor () -> Void)?
        init(_ onCancel: @escaping @MainActor () -> Void) {
            self.onCancel = onCancel
        }

        func cancel() {
            onCancel?(); onCancel = nil
        }
    }

    private var entries: [(UUID, @MainActor (Event) -> Void)] = []
    var count: Int {
        entries.count
    }

    func observe(_ handler: @escaping @MainActor (Event) -> Void) -> any IOSObservation {
        let id = UUID(); entries.append((id, handler))
        return Token { [weak self] in self?.entries.removeAll { $0.0 == id } }
    }

    func emit(_ event: Event) {
        entries.map(\.1).forEach { $0(event) }
    }
}

extension IOSFileLocation {
    static func make(_ wid: WSID, gen: UInt64, rel: String, url: URL, id: Data? = nil) -> Self {
        Self(workspaceID: wid, accessGeneration: gen, relativePath: rel, fileURL: url,
             resourceID: id.map { .init(rawValue: $0) })
    }
}

enum IOSWorkspaceFailureMapping {
    private static let cocoaMap: [Int: WSErr] = [
        NSFileReadNoSuchFileError: .notFound, NSFileNoSuchFileError: .notFound, NSUserCancelledError: .unavailable,
        NSFileReadNoPermissionError: .permissionDenied, NSFileWriteNoPermissionError: .permissionDenied,
        NSFileWriteFileExistsError: .alreadyExists, NSFileWriteVolumeReadOnlyError: .readOnly,
        NSUbiquitousFileUnavailableError: .offline, NSUbiquitousFileNotUploadedDueToQuotaError: .offline,
        NSUbiquitousFileUbiquityServerNotAvailable: .offline,
    ]
    private static let posixMap: [Int32: WSErr] = [
        ENOENT: .notFound, ENOTDIR: .notFound, EACCES: .permissionDenied,
        EPERM: .permissionDenied, EEXIST: .alreadyExists, EROFS: .readOnly,
    ]

    static func mapPOSIX(_ code: Int32, eloopAsExists: Bool = false) -> WSErr {
        (eloopAsExists && code == ELOOP) ? .alreadyExists : (posixMap[code] ?? .coordinationFailed)
    }

    static func map(_ error: Error) -> WSErr {
        if let fail = error as? WSErr { return fail }; if error is CancellationError { return .unavailable }
        let nsErr = error as NSError
        if nsErr.domain == NSCocoaErrorDomain {
            if let mapped = cocoaMap[nsErr.code] { return mapped }
            if (NSUbiquitousFileErrorMinimum ... NSUbiquitousFileErrorMaximum).contains(nsErr.code) { return .offline }
        }
        if nsErr.domain == NSPOSIXErrorDomain { return posixMap[Int32(nsErr.code)] ?? .coordinationFailed }
        return .coordinationFailed
    }

    static func rethrow(_ error: Error) throws -> Never {
        if error is CancellationError { throw error }; throw (error as? WSErr) ?? map(error)
    }
}

struct IOSSystemSecurityScopePort: IOSSecurityScopePort {
    func begin(url: URL, provenance: IOSAccessProvenance) -> IOSScopeAdmission {
        if url.startAccessingSecurityScopedResource() { return .started }
        let path = url.path(percentEncoded: false), fm = FileManager.default
        let ok = provenance == .appContainer ? fm.fileExists(atPath: path) : fm.isReadableFile(atPath: path)
        return ok ? .reachableWithoutNewScope : .denied
    }

    func end(url: URL) {
        url.stopAccessingSecurityScopedResource()
    }
}

struct IOSSystemBookmarkPort: IOSBookmarkPort {
    func bookmark(for url: URL) throws -> Data {
        do { return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) } catch {
            throw FailMap.map(error)
        }
    }

    func resolve(_ bookmark: Data) throws -> IOSBookmarkResolution {
        var stale = false
        do {
            let url = try URL(resolvingBookmarkData: bookmark,
                              options: [.withoutUI, .withoutMounting, .withoutImplicitStartAccessing],
                              relativeTo: nil, bookmarkDataIsStale: &stale)
            return .resolved(url, isStale: stale)
        } catch { return .init(url: nil, isStale: false, failure: FailMap.map(error)) }
    }
}

struct IOSSystemProviderIdentityPort: IOSProviderIdentityPort {
    func identity(for _: URL, relativePath _: String) -> Data? {
        nil
    }
}

final class IOSUserDefaultsRecentStore: IOSRecentWorkspaceStoring, @unchecked Sendable {
    static let defaultKey = "Plainsong.IOSRecentWorkspaceGrants"
    private let defaults: UserDefaults, key: String, cache = Mutex<[RecentRec]?>(nil)

    init(defaults: UserDefaults, key: String = IOSUserDefaultsRecentStore.defaultKey) {
        self.defaults = defaults; self.key = key
    }

    func load() -> [RecentRec] {
        cache.withLock { cached in
            if let cached { return cached }
            let items = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([RecentRec].self, from: $0) }
                ?? []
            cached = items; return items
        }
    }

    func save(_ items: [RecentRec]) {
        cache
            .withLock { $0 = items; if let data = try? JSONEncoder().encode(items) { defaults.set(data, forKey: key) } }
    }
}

final class IOSSystemWorkspaceWatcher: IOSWorkspaceChangeWatching, @unchecked Sendable {
    private let presenters = Mutex<[UUID: IOSRootFilePresenter]>([:])

    func start(root: URL, identity: WSID, sink: @escaping @Sendable (IOSExternalWorkspaceNotice) -> Void) {
        let pres = IOSRootFilePresenter(root: root, sink: sink)
        if let prev = presenters.withLock({ $0.updateValue(pres, forKey: identity.rawValue) }) {
            NSFileCoordinator.removeFilePresenter(prev)
        }
        NSFileCoordinator.addFilePresenter(pres)
    }

    func stop(identity: WSID) {
        if let prev = presenters.withLock({ $0.removeValue(forKey: identity.rawValue) }) {
            NSFileCoordinator.removeFilePresenter(prev)
        }
    }
}

final class IOSRootFilePresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let root: URL, resolvedRoot: URL, sink: @Sendable (IOSExternalWorkspaceNotice) -> Void
    let presentedItemURL: URL?, presentedItemOperationQueue: OperationQueue

    init(root: URL, sink: @escaping @Sendable (IOSExternalWorkspaceNotice) -> Void) {
        self.root = root; presentedItemURL = root; resolvedRoot = PathAuth.resolvedDirectory(root); self.sink = sink
        let queue = OperationQueue(); queue.name = "Plainsong.IOSWorkspaceChange"; queue.maxConcurrentOperationCount = 1
        presentedItemOperationQueue = queue
    }

    func presentedItemDidChange() {
        sink(.rootChanged)
    }

    func presentedItemDidMove(to _: URL) {
        sink(.rootMoved)
    }

    func presentedItemDidChangeUbiquityAttributes(_: Set<URLResourceKey>) {
        sink(.rootChanged)
    }

    func accommodatePresentedItemDeletion(completionHandler: @escaping (Error?) -> Void) {
        sink(.rootDeleted); completionHandler(nil)
    }

    func accommodatePresentedItemEviction(completionHandler: @escaping (Error?) -> Void) {
        sink(.offlineRoot); completionHandler(nil)
    }

    func presentedSubitemDidAppear(at url: URL) {
        if let rel = relPath(url) { sink(.changed(relativePath: rel)) }
    }

    func presentedSubitemDidChange(at url: URL) {
        if let rel = relPath(url) { sink(.changed(relativePath: rel)) }
    }

    func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) {
        switch (relPath(oldURL), relPath(newURL)) {
        case let (src?, dst?): sink(.moved(from: src, to: dst))
        case let (src?, nil): sink(.deleted(relativePath: src))
        case let (nil, dst?): sink(.changed(relativePath: dst))
        case (nil, nil): break
        }
    }

    func accommodatePresentedSubitemDeletion(at url: URL, completionHandler: @escaping (Error?) -> Void) {
        if let rel = relPath(url) { sink(.deleted(relativePath: rel)) }; completionHandler(nil)
    }

    private func relPath(_ url: URL) -> String? {
        PathAuth.relativeSpelling(root: root, resolvedRoot: resolvedRoot, file: url)
    }
}
