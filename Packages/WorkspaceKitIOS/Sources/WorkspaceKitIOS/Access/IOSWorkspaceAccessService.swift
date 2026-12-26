import Foundation
import MarkdownCore
import PreviewKitContracts
import WorkspaceCore

/// Files / iCloud access service owning grants, leases, bookmarks, snapshots, and staged image assets.
@MainActor
public final class IOSWorkspaceAccessService: IOSWorkspaceAccessProviding, PreviewAssetAccessChecking {
    let ports: IOSWorkspaceAccessPorts
    var records: [IOSWorkspaceIdentity: IOSWorkspaceScopeRecord] = [:]
    var stoppedRecordOrder: [IOSWorkspaceIdentity] = []
    var observations: [(UUID, IOSObservationHandle<IOSWorkspaceEvent>)] = []
    var ownedAssets: [UUID: IOSOwnedAssetRecord] = [:]
    var settledAssetOrder: [UUID] = []
    var pendingNotices: [IOSQueuedWorkspaceNotice.CoalescingKey: IOSQueuedWorkspaceNotice] = [:]
    var persistedLeaves: [UUID: IOSPersistedLeaf] = [:]
    var noticeFlushScheduled = false
    var recentRestoreRequests: [UUID: UUID] = [:]
    public var includesHiddenEntries = false
    public private(set) var assetDirectoryName = "assets"
    let maximumRecentItems = 10
    static let maxStoppedRecords = 64
    static let maxSettledOwnedAssets = 128

    init(ports: IOSWorkspaceAccessPorts) {
        self.ports = ports
    }

    public func setAssetDirectoryName(_ name: String) {
        assetDirectoryName = IOSWorkspacePathAuthority.normalizedAssetDirectory(name)
    }

    public func open(selectedURL: URL, scope: IOSWorkspaceScope) async throws -> IOSWorkspaceGrant {
        try Task.checkCancellation()
        return try await adopt(url: selectedURL, scope: scope, provenance: .userSelection, bookmark: nil)
    }

    public func openDestinationFolder(selectedURL: URL) async throws -> IOSWorkspaceGrant {
        try Task.checkCancellation()
        return try await adopt(
            url: selectedURL, scope: .directory, provenance: .userSelection, bookmark: nil, remembersRecent: false
        )
    }

    public func restore(bookmark: Data, scope: IOSWorkspaceScope) async throws -> IOSWorkspaceGrant {
        try Task.checkCancellation()
        let resolution: IOSBookmarkResolution
        do {
            resolution = try ports.bookmarks.resolve(bookmark)
        } catch {
            markUnusableBookmark(bookmark, after: error)
            try rethrowWorkspace(error)
        }
        if let failure = resolution.failure {
            if failure == .offline { throw IOSWorkspaceFailure.offline }
            markUnusableBookmark(bookmark, after: failure)
            throw failure
        }
        guard let url = resolution.url else {
            markBookmark(bookmark, status: .needsReselection)
            throw IOSWorkspaceFailure.permissionDenied
        }
        do {
            let grant = try await adopt(
                url: url, scope: scope, provenance: .bookmarkRestore,
                bookmark: resolution.isStale ? nil : bookmark
            )
            if resolution.isStale, let refreshed = records[grant.workspaceID]?.bookmark {
                replaceBookmark(bookmark, with: refreshed)
            }
            return grant
        } catch {
            markUnusableBookmark(bookmark, after: error)
            try rethrowWorkspace(error)
        }
    }

    public func acquireLease(for grant: IOSWorkspaceGrant) throws -> any IOSWorkspaceAccessLease {
        guard let record = records[grant.workspaceID],
              record.generation == grant.accessGeneration, !record.revoked, !record.stopped
        else { throw IOSWorkspaceFailure.grantChanged }
        guard IOSWorkspacePathAuthority.sameFile(record.rootURL, grant.rootURL), record.scope == grant.scope else {
            throw IOSWorkspaceFailure.outsideGrant
        }
        record.consumerCount += 1
        return IOSRetainedAccessLease(grant: record.grant, service: self)
    }

    public func invalidate(_ identity: IOSWorkspaceIdentity) -> UInt64 {
        guard let record = records[identity] else { return 0 }
        record.generation &+= 1
        record.latestRequestID = nil
        record.revoked = true
        record.cancelRefreshes()
        let generation = record.generation
        publish(.invalidated(workspaceID: identity, generation: generation))
        stopIfIdle(record)
        return generation
    }

    public func currentGrant(for identity: IOSWorkspaceIdentity) -> IOSWorkspaceGrant? {
        guard let record = records[identity], !record.stopped else { return nil }
        return record.grant
    }

    public func snapshot(for identity: IOSWorkspaceIdentity) -> IOSWorkspaceSnapshot? {
        records[identity]?.latestSnapshot
    }

    public func refresh(_ grant: IOSWorkspaceGrant) async throws -> IOSWorkspaceSnapshot {
        try await refresh(grant, requestID: UUID())
    }

    public func observe(_ handler: @escaping @MainActor (IOSWorkspaceEvent) -> Void) -> any IOSObservation {
        let observation = IOSObservationHandle(handler: handler)
        let token = observation.token
        observations.append((token, observation))
        observation.onCancel = { [weak self] in
            self?.observations.removeAll { $0.0 == token }
        }
        return observation
    }

    public func isCurrent(_ context: PreviewAssetAccessContext) -> Bool {
        matchingRecord(context) != nil
    }

    public func expansionState(for workspaceID: IOSWorkspaceIdentity) -> WorkspaceExpansionState? {
        guard let record = records[workspaceID], !record.stopped else { return nil }
        if let expansion = record.expansion { return expansion }
        guard let snapshot = record.latestSnapshot,
              case let .applied(_, state) = WorkspaceSnapshotReconciler.reconcile(previous: nil, snapshot: snapshot)
        else { return nil }
        record.expansion = state
        return state
    }

    public func updateExpansion(_ state: WorkspaceExpansionState) throws {
        guard let record = records[state.workspaceID],
              !record.revoked, !record.stopped, record.generation == state.accessGeneration
        else { throw IOSWorkspaceFailure.grantChanged }
        record.expansion = state
    }

    public func previewContext(for grant: IOSWorkspaceGrant) -> PreviewAssetAccessContext? {
        guard let record = records[grant.workspaceID],
              !record.revoked, !record.stopped, record.generation == grant.accessGeneration
        else { return nil }
        return PreviewAssetAccessContext(
            allowedRoot: record.rootURL, rootToken: record.rootToken,
            grantIdentity: record.workspaceID.rawValue, accessGeneration: record.generation
        )
    }
}

extension IOSWorkspaceAccessService {
    func authorizes(workspaceID: IOSWorkspaceIdentity, generation: UInt64) -> Bool {
        guard let record = records[workspaceID] else { return false }
        return record.generation == generation && !record.revoked && !record.stopped
    }

    func refresh(_ grant: IOSWorkspaceGrant, requestID: UUID) async throws -> IOSWorkspaceSnapshot {
        let lease = try acquireLease(for: grant)
        defer { lease.release() }
        return try await directorySnapshot(for: grant, lease: lease, requestID: requestID)
    }

    func releaseConsumer(_ lease: IOSRetainedAccessLease) {
        guard let record = records[lease.grant.workspaceID] else { return }
        if record.consumerCount > 0 { record.consumerCount -= 1 }
        stopIfIdle(record)
    }

    func adopt(
        url: URL, scope: IOSWorkspaceScope, provenance: IOSAccessProvenance,
        bookmark explicitBookmark: Data?, remembersRecent: Bool = true
    ) async throws -> IOSWorkspaceGrant {
        guard url.isFileURL else { throw IOSWorkspaceFailure.invalidPath }
        let admission = ports.scope.begin(url: url, provenance: provenance)
        guard admission != .denied else { throw IOSWorkspaceFailure.permissionDenied }
        let displayName = url.lastPathComponent
        let relative = displayName.isEmpty ? "file" : displayName
        do {
            let item = try await boundedMetadata(url: url, relativePath: relative, root: url) { _ in
                await MainActor.run { if admission == .started { self.ports.scope.end(url: url) } }
            }
            try Task.checkCancellation()
            if (scope == .directory) != item.isDirectory { throw IOSWorkspaceFailure.invalidPath }
            if item.isSymlink { throw IOSWorkspaceFailure.outsideGrant }
            let rawID = ports.identity.identity(for: url, relativePath: relative)
            let providerIdentity = rawID.flatMap { $0.isEmpty ? nil : $0 }
            let bookmark = try explicitBookmark ?? ports.bookmarks.bookmark(for: url)
            try Task.checkCancellation()
            let resolvedRoot = item.provedURL ?? IOSWorkspacePathAuthority.resolvedDirectory(url)
            let record = IOSWorkspaceScopeRecord(
                workspaceID: IOSWorkspaceIdentity(rawValue: UUID()),
                rootURL: url, resolvedRootURL: resolvedRoot, scope: scope,
                rootToken: UUID(), displayName: displayName, generation: 1
            )
            record.providerIdentity = providerIdentity
            record.mustStop = admission == .started
            record.bookmark = bookmark
            records[record.workspaceID] = record
            if remembersRecent { remember(record: record, bookmark: bookmark) }
            startWatching(record)
            return record.grant
        } catch let draining as IOSDrainingCoordinationFailure {
            try throwDraining(draining)
        } catch {
            if admission == .started { ports.scope.end(url: url) }
            throw error
        }
    }

    func matchingRecord(_ context: PreviewAssetAccessContext) -> IOSWorkspaceScopeRecord? {
        guard let record = records[IOSWorkspaceIdentity(rawValue: context.grantIdentity)],
              record.rootToken == context.rootToken, record.generation == context.accessGeneration,
              !record.revoked, !record.stopped,
              IOSWorkspacePathAuthority.sameFile(record.rootURL, context.allowedRoot)
        else { return nil }
        return record
    }

    func record(for lease: any IOSWorkspaceAccessLease) throws -> IOSWorkspaceScopeRecord {
        guard !lease.isReleased, let record = records[lease.grant.workspaceID],
              record.generation == lease.grant.accessGeneration
        else { throw IOSWorkspaceFailure.grantChanged }
        guard !record.stopped else { throw IOSWorkspaceFailure.permissionDenied }
        return record
    }

    func admit(
        location: IOSFileLocation, lease: any IOSWorkspaceAccessLease,
        operationID: UUID, requestID: UUID?
    ) throws -> IOSOperationTicket {
        let record = try record(for: lease)
        guard location.workspaceID == record.workspaceID else { throw IOSWorkspaceFailure.outsideGrant }
        guard location.accessGeneration == record.generation else { throw IOSWorkspaceFailure.grantChanged }
        try authorize(location, record: record)
        if let requestID { record.latestRequestID = requestID }
        record.operationCount += 1
        return IOSOperationTicket(
            workspaceID: record.workspaceID, generation: record.generation,
            rootToken: record.rootToken, operationID: operationID, requestID: requestID
        )
    }

    func authorize(_ location: IOSFileLocation, record: IOSWorkspaceScopeRecord) throws {
        guard location.fileURL.isFileURL else { throw IOSWorkspaceFailure.invalidPath }
        if record.scope == .singleFile {
            guard IOSWorkspacePathAuthority.sameFile(record.rootURL, location.fileURL) else {
                throw IOSWorkspaceFailure.outsideGrant
            }
            guard WorkspaceRelativePath(spelling: location.relativePath) != nil else {
                throw IOSWorkspaceFailure.invalidPath
            }
            let expected = WorkspaceRelativePath(spelling: record.displayName) != nil ? record.displayName : "file"
            guard location.relativePath.utf8.elementsEqual(expected.utf8) else {
                throw IOSWorkspaceFailure.outsideGrant
            }
            return
        }
        guard IOSWorkspacePathAuthority.directoryContains(
            root: record.rootURL, file: location.fileURL, relativePath: location.relativePath
        ) else { throw IOSWorkspaceFailure.outsideGrant }
    }

    func accept(_ ticket: IOSOperationTicket) throws -> IOSWorkspaceScopeRecord {
        guard let record = records[ticket.workspaceID],
              ticket.generation == record.generation, ticket.rootToken == record.rootToken
        else { throw IOSWorkspaceFailure.grantChanged }
        if let requestID = ticket.requestID, record.latestRequestID != requestID {
            throw IOSWorkspaceFailure.grantChanged
        }
        return record
    }

    func finish(_ ticket: IOSOperationTicket) {
        guard let record = records[ticket.workspaceID] else { return }
        if record.operationCount > 0 { record.operationCount -= 1 }
        stopIfIdle(record)
    }

    func retainOperation(workspaceID: IOSWorkspaceIdentity) -> IOSOperationTicket? {
        guard let record = records[workspaceID], !record.stopped else { return nil }
        record.operationCount += 1
        return IOSOperationTicket(
            workspaceID: record.workspaceID, generation: record.generation,
            rootToken: record.rootToken, operationID: UUID(), requestID: nil
        )
    }

    func stopIfIdle(_ record: IOSWorkspaceScopeRecord) {
        guard record.revoked, record.isIdle, !record.stopped else { return }
        record.stopped = true
        record.pruneStopped()
        ports.watcher.stop(identity: record.workspaceID)
        if record.mustStop { ports.scope.end(url: record.rootURL) }
        stoppedRecordOrder.append(record.workspaceID)
        while stoppedRecordOrder.count > Self.maxStoppedRecords {
            let evicted = stoppedRecordOrder.removeFirst()
            if records[evicted]?.stopped == true { records[evicted] = nil }
        }
    }

    func publish(_ event: IOSWorkspaceEvent) {
        for handler in observations.compactMap(\.1.handler) {
            handler(event)
        }
    }

    func publishSnapshot(_ snapshot: IOSWorkspaceSnapshot, record: IOSWorkspaceScopeRecord) throws {
        guard snapshot.workspaceID == record.workspaceID, snapshot.accessGeneration == record.generation else {
            throw IOSWorkspaceFailure.grantChanged
        }
        if let existing = record.expansion {
            guard case let .applied(_, state) = WorkspaceSnapshotReconciler.reconcile(
                previous: existing, snapshot: snapshot
            ) else { throw IOSWorkspaceFailure.grantChanged }
            record.expansion = state
        }
        record.latestSnapshot = snapshot
        publish(.snapshotChanged(snapshot))
    }
}

@MainActor
final class IOSRetainedAccessLease: IOSWorkspaceAccessLease {
    let grant: IOSWorkspaceGrant
    private(set) var isReleased = false
    private weak var service: IOSWorkspaceAccessService?

    init(grant: IOSWorkspaceGrant, service: IOSWorkspaceAccessService) {
        self.grant = grant
        self.service = service
    }

    func release() {
        guard !isReleased else { return }
        isReleased = true
        service?.releaseConsumer(self)
    }

    func authorizesCapturedGeneration() -> Bool {
        guard !isReleased, let service else { return false }
        return service.authorizes(workspaceID: grant.workspaceID, generation: grant.accessGeneration)
    }

    var accessService: IOSWorkspaceAccessService? {
        service
    }
}
