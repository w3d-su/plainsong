import Foundation
import MarkdownCore
import WorkspaceCore

enum IOSAccessProvenance: Sendable { case userSelection, bookmarkRestore, appContainer }
enum IOSScopeAdmission: Equatable, Sendable { case started, reachableWithoutNewScope, denied }

struct IOSBookmarkResolution: Sendable {
    var url: URL?
    var isStale: Bool
    var failure: IOSWorkspaceFailure?
    static func resolved(_ url: URL, isStale: Bool) -> Self {
        Self(url: url, isStale: isStale, failure: nil)
    }
}

struct IOSWorkspaceFileItem: Sendable {
    var relativePath: String
    var url: URL
    var isDirectory: Bool
    var isSymlink: Bool
    var fileSize: Int?
    var availability: IOSFileAvailability
    /// Nil means the provider did not supply a stable identity. Never an inode or URL.
    var providerIdentity: Data?
    /// Real path used for the coordinated read or listing. `url` stays the logical grant location.
    var provedURL: URL?
}

struct IOSWorkspaceFilePayload: Sendable {
    var data: Data
    var coordinatedURL: URL
}

struct IOSPersistedLeaf: Sendable {
    var url: URL
    var relativePath: String
    var byteCount: Int
    var providerIdentity: Data?
    var root: URL
}

/// The provider persisted a leaf and a later read of that leaf failed. The bytes may still be on disk.
struct IOSFilePersistedButUnreadable: Error, Sendable {
    var leaf: IOSPersistedLeaf
    var reason: IOSWorkspaceFailure
}

/// A write reached disk and this generation can no longer publish it.
struct IOSUnpublishedLeaf: Error, Sendable {
    var operationID: UUID
    var workspaceID: IOSWorkspaceIdentity
    var generation: UInt64
    var leaf: IOSPersistedLeaf
    var reason: IOSWorkspaceFailure
}

/// The caller already observed this failure. `onDrain` finishes the operation after the port returns.
struct IOSDrainingCoordinationFailure: Error {
    var isCancellation: Bool
    var failure: IOSWorkspaceFailure
}

/// Stage already returned this failure. The drain still holds the lease until the port returns.
struct IOSStageLeaseHandoff: Error {
    var failure: IOSAssetStageFailure
}

struct IOSDetachedAdmission: Sendable {
    var ticket: IOSOperationTicket
    var files: any IOSWorkspaceFilePort
    var timeoutNanoseconds: UInt64
    var includesHiddenEntries: Bool
    var scope: IOSWorkspaceScope
    var rootURL: URL
    var resolvedRootPath: String?
    var displayName: String
    var previousIDs: [WorkspacePathByteKey: UUID]
}

enum IOSExternalWorkspaceNotice: Sendable {
    /// Root notices must not share a pending slot with any child path spelling.
    enum CoalescingKey: Hashable, Sendable {
        case rootDeleted, rootMoved, offlineRoot, rootChanged
        case relativePath(WorkspacePathByteKey)

        var flushPriority: Int {
            switch self {
            case .rootDeleted, .rootMoved: 0
            case .offlineRoot: 1
            case .rootChanged: 2
            case .relativePath: 3
            }
        }
    }

    case rootChanged, rootDeleted, rootMoved, offlineRoot
    case changed(relativePath: String)
    case deleted(relativePath: String)
    case moved(from: String, to: String)
    case availability(relativePath: String, IOSFileAvailability)

    var coalesceKey: CoalescingKey {
        switch self {
        case .rootChanged: .rootChanged
        case .rootDeleted: .rootDeleted
        case .rootMoved: .rootMoved
        case .offlineRoot: .offlineRoot
        case let .changed(path), let .deleted(path), let .availability(path, _):
            .relativePath(WorkspacePathByteKey(path))
        case let .moved(from, _): .relativePath(WorkspacePathByteKey(from))
        }
    }
}

struct IOSQueuedWorkspaceNotice: Sendable {
    struct CoalescingKey: Hashable, Sendable {
        let workspaceID: IOSWorkspaceIdentity
        let generation: UInt64
        let rootToken: UUID
        let notice: IOSExternalWorkspaceNotice.CoalescingKey
    }

    var workspaceID: IOSWorkspaceIdentity
    var generation: UInt64
    var rootToken: UUID
    var notice: IOSExternalWorkspaceNotice

    var coalesceKey: CoalescingKey {
        CoalescingKey(
            workspaceID: workspaceID, generation: generation, rootToken: rootToken, notice: notice.coalesceKey
        )
    }
}

public enum IOSRecentWorkspaceStatus: String, Codable, Sendable {
    case available, needsReselection
}

/// A recent successful open. Bookmark bytes stay in the store and are not on this value.
public struct IOSRecentWorkspaceItem: Equatable, Sendable {
    public let recordID: UUID
    public let displayName: String
    public let scope: IOSWorkspaceScope
    public let openedAt: Date
    public let providerIdentity: Data?
    public let status: IOSRecentWorkspaceStatus

    public init(
        recordID: UUID, displayName: String, scope: IOSWorkspaceScope,
        openedAt: Date, providerIdentity: Data?, status: IOSRecentWorkspaceStatus
    ) {
        self.recordID = recordID
        self.displayName = displayName
        self.scope = scope
        self.openedAt = openedAt
        self.providerIdentity = providerIdentity
        self.status = status
    }
}

struct IOSStoredRecentWorkspace: Codable, Equatable, Sendable {
    var recordID: UUID
    var displayName: String
    var scope: IOSWorkspaceScope
    var openedAt: Date
    var providerIdentity: Data?
    var status: IOSRecentWorkspaceStatus
    var bookmark: Data
    /// Private list-matching metadata only. It never authorizes access or replaces
    /// bookmark resolution, scope admission, or a live grant. Nil supports old stores.
    var metadataPath: Data?

    var item: IOSRecentWorkspaceItem {
        IOSRecentWorkspaceItem(
            recordID: recordID, displayName: displayName, scope: scope,
            openedAt: openedAt, providerIdentity: providerIdentity, status: status
        )
    }
}

struct IOSOperationTicket: Sendable {
    var workspaceID: IOSWorkspaceIdentity
    var generation: UInt64
    var rootToken: UUID
    var operationID: UUID
    var requestID: UUID?
}

struct IOSOwnedAssetRecord: Sendable {
    var operationID: UUID
    var ownershipToken: UUID
    var rootRelative: String
    var url: URL
    var rootURL: URL
    /// Provider identity captured at create. Nil cannot prove a later delete.
    var providerIdentity: Data?
    var byteCount: Int
    var committed = false
    var removed = false
}

protocol IOSSecurityScopePort: Sendable {
    func begin(url: URL, provenance: IOSAccessProvenance) -> IOSScopeAdmission
    func end(url: URL)
}

protocol IOSBookmarkPort: Sendable {
    func bookmark(for url: URL) throws -> Data
    func resolve(_ bookmark: Data) throws -> IOSBookmarkResolution
}

protocol IOSProviderIdentityPort: Sendable {
    /// Stable File Provider bytes, or nil when the system only offers an inode, document id, or URL.
    func identity(for url: URL, relativePath: String) -> Data?
}

protocol IOSWorkspaceFilePort: Sendable {
    func metadata(url: URL, relativePath: String, root: URL) async throws -> IOSWorkspaceFileItem
    func list(url: URL, relativePath: String, root: URL) async throws -> [IOSWorkspaceFileItem]
    func readFile(
        url: URL, relativePath: String, maximumByteCount: Int, root: URL
    ) async throws -> IOSWorkspaceFilePayload
    func createFile(url: URL, relativePath: String, data: Data, root: URL) async throws -> IOSWorkspaceFileItem
    /// Identity check and delete run inside one coordinated write. A nil or mismatched identity must not delete.
    func removeIfOwned(url: URL, relativePath: String, root: URL, providerIdentity: Data) async throws
}

extension IOSWorkspaceFilePort {
    func list(
        url: URL, relativePath: String, root: URL, resolvedRootPath _: String?
    ) async throws -> [IOSWorkspaceFileItem] {
        try await list(url: url, relativePath: relativePath, root: root)
    }
}

protocol IOSRecentWorkspaceStoring: Sendable {
    func load() -> [IOSStoredRecentWorkspace]
    func save(_ items: [IOSStoredRecentWorkspace])
}

protocol IOSWorkspaceChangeWatching: Sendable {
    func start(
        root: URL, identity: IOSWorkspaceIdentity,
        sink: @escaping @Sendable (IOSExternalWorkspaceNotice) -> Void
    )
    func stop(identity: IOSWorkspaceIdentity)
}

struct IOSWorkspaceAccessPorts: Sendable {
    var scope: any IOSSecurityScopePort
    var bookmarks: any IOSBookmarkPort
    var identity: any IOSProviderIdentityPort
    var files: any IOSWorkspaceFilePort
    var recents: any IOSRecentWorkspaceStoring
    var watcher: any IOSWorkspaceChangeWatching
    var clock: @Sendable () -> Date
    var coordinationTimeoutNanoseconds: UInt64
    var watcherDebounceNanoseconds: UInt64 = 300_000_000
    var watcherMaxDelayNanoseconds: UInt64 = 2_000_000_000

    static let defaultTimeoutNanoseconds: UInt64 = 5_000_000_000
}

@MainActor
public enum IOSWorkspaceAccessFactory {
    /// Production Files / iCloud service. The app injects it.
    public static func makeProduction(
        recents: UserDefaults = .standard,
        recentKey: String = "Plainsong.IOSRecentWorkspaceGrants"
    ) -> IOSWorkspaceAccessService {
        IOSWorkspaceAccessService(ports: IOSSystemAccessPorts.make(recents: recents, recentKey: recentKey))
    }
}

@MainActor
final class IOSWorkspaceScopeRecord {
    let workspaceID: IOSWorkspaceIdentity
    let rootURL: URL
    let resolvedRootURL: URL
    let scope: IOSWorkspaceScope
    let rootToken: UUID
    let displayName: String
    var generation: UInt64
    var providerIdentity: Data?
    var consumerCount = 0
    var operationCount = 0
    var mustStop = false
    var stopped = false
    /// Set by invalidate. Scope ends only after this is set and every lease and operation has drained.
    var revoked = false
    var latestSnapshot: IOSWorkspaceSnapshot?
    var latestRequestID: UUID?
    var bookmark: Data?
    var recentRecordID: UUID?
    var activeRefreshTask: Task<Void, Never>?
    var refreshDebounceTask: Task<Void, Never>?
    var firstPendingRefreshAt: ContinuousClock.Instant?

    init(
        workspaceID: IOSWorkspaceIdentity, rootURL: URL, resolvedRootURL: URL,
        scope: IOSWorkspaceScope, rootToken: UUID, displayName: String, generation: UInt64
    ) {
        self.workspaceID = workspaceID
        self.rootURL = rootURL
        self.resolvedRootURL = resolvedRootURL
        self.scope = scope
        self.rootToken = rootToken
        self.displayName = displayName
        self.generation = generation
    }

    var grant: IOSWorkspaceGrant {
        IOSWorkspaceGrant(workspaceID: workspaceID, rootURL: rootURL, accessGeneration: generation, scope: scope)
    }

    var isIdle: Bool {
        consumerCount == 0 && operationCount == 0
    }

    func cancelRefreshes() {
        activeRefreshTask?.cancel()
        activeRefreshTask = nil
        refreshDebounceTask?.cancel()
        refreshDebounceTask = nil
        firstPendingRefreshAt = nil
    }

    func pruneStopped() {
        cancelRefreshes()
        latestSnapshot = nil
        latestRequestID = nil
        bookmark = nil
    }
}

@MainActor
final class IOSObservationHandle<Event>: IOSObservation {
    let token = UUID()
    var handler: (@MainActor (Event) -> Void)?
    var onCancel: (@MainActor () -> Void)?

    init(handler: @escaping @MainActor (Event) -> Void) {
        self.handler = handler
    }

    func cancel() {
        handler = nil
        onCancel?()
        onCancel = nil
    }
}

enum IOSWorkspaceFailureMapping {
    private static let cocoaMap: [Int: IOSWorkspaceFailure] = [
        NSFileReadNoSuchFileError: .notFound, NSFileNoSuchFileError: .notFound,
        NSFileReadNoPermissionError: .permissionDenied, NSFileWriteNoPermissionError: .permissionDenied,
        NSFileWriteFileExistsError: .alreadyExists, NSFileWriteVolumeReadOnlyError: .readOnly,
        NSUserCancelledError: .unavailable, NSUbiquitousFileUnavailableError: .offline,
        NSUbiquitousFileNotUploadedDueToQuotaError: .offline,
        NSUbiquitousFileUbiquityServerNotAvailable: .offline,
    ]
    private static let posixMap: [Int32: IOSWorkspaceFailure] = [
        ENOENT: .notFound, ENOTDIR: .notFound, EACCES: .permissionDenied, EPERM: .permissionDenied,
        EEXIST: .alreadyExists, EROFS: .readOnly,
    ]

    static func map(_ error: Error) -> IOSWorkspaceFailure {
        if let failure = error as? IOSWorkspaceFailure { return failure }
        if error is CancellationError { return .unavailable }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            if let mapped = cocoaMap[nsError.code] { return mapped }
            if (NSUbiquitousFileErrorMinimum ... NSUbiquitousFileErrorMaximum).contains(nsError.code) {
                return .offline
            }
        }
        if nsError.domain == NSPOSIXErrorDomain, let mapped = posixMap[Int32(nsError.code)] { return mapped }
        return .coordinationFailed
    }
}

func rethrowWorkspace(_ error: Error) throws -> Never {
    if error is CancellationError { throw error }
    throw (error as? IOSWorkspaceFailure) ?? IOSWorkspaceFailureMapping.map(error)
}

func throwDraining(_ draining: IOSDrainingCoordinationFailure) throws -> Never {
    if draining.isCancellation { throw CancellationError() }
    throw draining.failure
}

func workspaceFailure(_ error: Error) -> IOSWorkspaceFailure? {
    error is CancellationError ? nil : ((error as? IOSWorkspaceFailure) ?? IOSWorkspaceFailureMapping.map(error))
}
