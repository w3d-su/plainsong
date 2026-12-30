import Foundation
import MarkdownCore
import PreviewKitContracts
import WorkspaceCore

@MainActor
public enum IOSWorkspaceAccessFactory {
    public static func makeProduction(
        recents: UserDefaults = .standard, recentKey: String = "Plainsong.IOSRecentWorkspaceGrants"
    ) -> IOSWorkspaceAccessService {
        .init(ports: .init(
            scope: IOSSystemSecurityScopePort(), bookmarks: IOSSystemBookmarkPort(),
            identity: IOSSystemProviderIdentityPort(), files: IOSSystemWorkspaceFilePort(),
            recents: IOSUserDefaultsRecentStore(defaults: recents, key: recentKey),
            watcher: IOSSystemWorkspaceWatcher(), clock: { Date() },
            coordinationTimeoutNanoseconds: IOSWorkspaceAccessPorts.defaultTimeoutNanoseconds
        ))
    }
}

/// Files / iCloud access service owning grants, leases, bookmarks, snapshots, and staged image assets.
@MainActor
public final class IOSWorkspaceAccessService: IOSWorkspaceAccessProviding, PreviewAssetAccessChecking {
    let ports: IOSWorkspaceAccessPorts, observations = IOSObservationBag<IOSWorkspaceEvent>()
    var records: [WSID: ScopeRec] = [:], stoppedRecordOrder: [WSID] = []
    var ownedAssets: [UUID: IOSOwnedAssetRecord] = [:], settledAssetOrder: [UUID] = []
    var pendingNotices: [IOSQueuedWorkspaceNotice.Key: IOSQueuedWorkspaceNotice] = [:]
    var persistedLeaves: [UUID: IOSPersistedLeaf] = [:], noticeFlushScheduled = false
    var recentRestoreRequests: [UUID: UUID] = [:]
    public var includesHiddenEntries = false
    public private(set) var assetDirectoryName = "assets"
    let maximumRecentItems = 10
    static let maxStoppedRecords = 64, maxSettledOwnedAssets = 128

    init(ports: IOSWorkspaceAccessPorts) {
        self.ports = ports
    }

    public func setAssetDirectoryName(_ name: String) {
        assetDirectoryName = PathAuth.normalizedAssetDirectory(name)
    }

    public func open(selectedURL: URL, scope: IOSWorkspaceScope) async throws -> IOSWorkspaceGrant {
        try Task.checkCancellation(); return try await adopt(selectedURL, scope, .userSelection, nil)
    }

    public func openDestinationFolder(selectedURL: URL) async throws -> IOSWorkspaceGrant {
        try Task.checkCancellation()
        return try await adopt(selectedURL, .directory, .userSelection, nil, recent: false)
    }

    public func restore(bookmark: Data, scope: IOSWorkspaceScope) async throws -> IOSWorkspaceGrant {
        try Task.checkCancellation()
        do {
            let res = try ports.bookmarks.resolve(bookmark); if let fail = res.failure { throw fail }
            guard let url = res.url else { throw WSErr.permissionDenied }
            let grant = try await adopt(url, scope, .bookmarkRestore, res.isStale ? nil : bookmark)
            if res.isStale, let fresh = records[grant.workspaceID]?.bookmark {
                mutateRecents { items in
                    var hit = false
                    for idx in items.indices where items[idx].bookmark == bookmark {
                        items[idx].bookmark = fresh; items[idx].status = .available; items[idx].openedAt = ports.clock()
                        hit = true
                    }
                    return hit
                }
            }
            return grant
        } catch {
            if (error as? WSErr) != .offline { markUnusableBookmark(bookmark, after: error) }
            try FailMap.rethrow(error)
        }
    }

    public func acquireLease(for grant: IOSWorkspaceGrant) throws -> any IOSWorkspaceAccessLease {
        guard let rec = liveRecord(grant.workspaceID, grant.accessGeneration) else { throw WSErr.grantChanged }
        guard PathAuth.sameFile(rec.rootURL, grant.rootURL), rec.scope == grant.scope else { throw WSErr.outsideGrant }
        rec.consumerCount += 1; return IOSRetainedAccessLease(grant: rec.grant, service: self)
    }

    public func invalidate(_ identity: IOSWorkspaceIdentity) -> UInt64 {
        guard let rec = records[identity] else { return 0 }
        rec.generation &+= 1; rec.latestRequestID = nil; rec.revoked = true; rec.cancelRefreshes()
        let gen = rec.generation; observations.emit(.invalidated(workspaceID: identity, generation: gen))
        stopIfIdle(rec); return gen
    }

    public func currentGrant(for identity: IOSWorkspaceIdentity) -> IOSWorkspaceGrant? {
        records[identity].flatMap { $0.stopped ? nil : $0.grant }
    }

    public func snapshot(for identity: IOSWorkspaceIdentity) -> IOSWorkspaceSnapshot? {
        records[identity]?.latestSnapshot
    }

    public func refresh(_ grant: IOSWorkspaceGrant) async throws -> IOSWorkspaceSnapshot {
        try await refresh(grant, requestID: UUID())
    }

    public func observe(_ handler: @escaping @MainActor (IOSWorkspaceEvent) -> Void) -> any IOSObservation {
        observations.observe(handler)
    }

    public func isCurrent(_ context: PreviewAssetAccessContext) -> Bool {
        matchingRecord(context) != nil
    }

    public func expansionState(for workspaceID: IOSWorkspaceIdentity) -> WorkspaceExpansionState? {
        guard let rec = records[workspaceID], !rec.stopped else { return nil }
        if let exp = rec.expansion { return exp }
        guard let snap = rec.latestSnapshot,
              case let .applied(_, state) = WorkspaceSnapshotReconciler.reconcile(previous: nil, snapshot: snap)
        else { return nil }
        rec.expansion = state; return state
    }

    public func updateExpansion(_ state: WorkspaceExpansionState) throws {
        guard let rec = liveRecord(state.workspaceID, state.accessGeneration) else { throw WSErr.grantChanged }
        rec.expansion = state
    }

    public func previewContext(for grant: IOSWorkspaceGrant) -> PreviewAssetAccessContext? {
        guard let rec = liveRecord(grant.workspaceID, grant.accessGeneration) else { return nil }
        return .init(allowedRoot: rec.rootURL, rootToken: rec.rootToken,
                     grantIdentity: rec.workspaceID.rawValue, accessGeneration: rec.generation)
    }

    public func recentItems() -> [IOSRecentWorkspaceItem] {
        ports.recents.load().map {
            .init(recordID: $0.recordID, displayName: $0.displayName, scope: $0.scope, openedAt: $0.openedAt,
                  providerIdentity: $0.providerIdentity, status: $0.status)
        }
    }

    public func removeRecent(recordID: UUID) {
        recentRestoreRequests[recordID] = nil
        mutateRecents { items in
            let prev = items.count; items.removeAll { $0.recordID == recordID }; return items.count != prev
        }
    }

    public func restoreRecent(recordID: UUID) async throws -> IOSWorkspaceGrant {
        try Task.checkCancellation()
        guard let cap = ports.recents.load().first(where: { $0.recordID == recordID }) else { throw WSErr.notFound }
        guard cap.status == .available else { throw WSErr.permissionDenied }
        guard recentRestoreRequests[recordID] == nil else { throw WSErr.unavailable }
        let reqID = UUID(); recentRestoreRequests[recordID] = reqID
        defer { if recentRestoreRequests[recordID] == reqID { recentRestoreRequests[recordID] = nil } }
        let grant: WSGrant
        do { grant = try await restore(bookmark: cap.bookmark, scope: cap.scope) } catch {
            if let fail = error as? WSErr, [.permissionDenied, .notFound, .invalidPath, .outsideGrant].contains(fail) {
                markNeedsReselection { $0.recordID == recordID }
            }
            throw error
        }
        let wid = grant.workspaceID
        guard let rec = records[wid],
              let remID = rec.recentRecordID else { _ = invalidate(wid); throw WSErr.grantChanged }
        let still = recentRestoreRequests[recordID] == reqID, cancelled = Task.isCancelled
        mutateRecents(trim: true) { items in
            let rem = items.first { $0.recordID == remID }
            items.removeAll { $0.recordID == remID || $0.recordID == recordID }
            if still {
                var kept = cancelled ? cap : (rem ?? cap); kept.recordID = recordID; items.insert(kept, at: 0)
            }
            return true
        }
        rec.recentRecordID = still ? recordID : nil
        guard still, !cancelled else { _ = invalidate(wid); throw cancelled ? CancellationError() : WSErr.notFound }
        return grant
    }
}

extension IOSWorkspaceAccessService {
    func mutateRecents(trim: Bool = false, _ update: (inout [RecentRec]) -> Bool) {
        var items = ports.recents.load(); guard update(&items) else { return }
        if trim, items.count > maximumRecentItems { items.removeLast(items.count - maximumRecentItems) }
        ports.recents.save(items)
    }

    func markNeedsReselection(_ match: (RecentRec) -> Bool) {
        mutateRecents { items in
            var changed = false
            for idx in items.indices where match(items[idx]) && items[idx].status != .needsReselection {
                items[idx].status = .needsReselection; changed = true
            }
            return changed
        }
    }

    func markUnusableBookmark(_ bookmark: Data, after error: Error) {
        let bad: [WSErr] = [.permissionDenied, .invalidPath, .outsideGrant, .requiresDirectoryGrant, .notFound]
        if !(error is CancellationError),
           bad.contains(FailMap.map(error)) { markNeedsReselection { $0.bookmark == bookmark } }
    }

    func remember(record: ScopeRec, bookmark: Data) {
        let pathBytes = Data(PathAuth.pathBytes(record.rootURL))
        mutateRecents(trim: true) { items in
            let restoringID = items.first {
                recentRestoreRequests[$0.recordID] != nil && $0.bookmark == bookmark && $0.scope == record.scope
            }?.recordID
            let matched = Set(items.filter { item in
                guard item.scope == record.scope else { return false }
                if let id = record.providerIdentity, item.providerIdentity == id { return true }
                if let path = item.metadataPath { return path == pathBytes }
                guard let res = try? ports.bookmarks.resolve(item.bookmark), res.failure == nil,
                      let url = res.url, url.isFileURL else { return false }
                return Data(PathAuth.pathBytes(url)) == pathBytes
            }.map(\.recordID))
            let recID = restoringID ?? items.first { matched.contains($0.recordID) }?.recordID ?? UUID()
            items.removeAll { $0.recordID == recID || matched.contains($0.recordID) }; record.recentRecordID = recID
            items.insert(.init(recordID: recID, displayName: record.displayName, scope: record.scope,
                               openedAt: ports.clock(), providerIdentity: record.providerIdentity,
                               status: .available, bookmark: bookmark, metadataPath: pathBytes), at: 0)
            return true
        }
    }

    func liveRecord(_ id: WSID, _ gen: UInt64) -> ScopeRec? {
        guard let rec = records[id], !rec.revoked, !rec.stopped, rec.generation == gen else { return nil }; return rec
    }

    func refresh(_ grant: WSGrant, requestID: UUID) async throws -> IOSWorkspaceSnapshot {
        let lease = try acquireLease(for: grant); defer { lease.release() }
        return try await directorySnapshot(for: grant, lease: lease, requestID: requestID)
    }

    func adopt(
        _ url: URL, _ scope: IOSWorkspaceScope, _ prov: IOSAccessProvenance, _ explicitBM: Data?, recent: Bool = true
    ) async throws -> WSGrant {
        guard url.isFileURL else { throw WSErr.invalidPath }
        let adm = ports.scope.begin(url: url, provenance: prov)
        guard adm != .denied else { throw WSErr.permissionDenied }
        let name = url.lastPathComponent, rel = name.isEmpty ? "file" : name
        do {
            let item = try await boundedMeta(url: url, rel: rel, root: url) { _ in
                await MainActor.run { if adm == .started { self.ports.scope.end(url: url) } }
            }
            try Task.checkCancellation(); if (scope == .directory) != item.isDirectory { throw WSErr.invalidPath }
            if item.isSymlink { throw WSErr.outsideGrant }
            let rawID = ports.identity.identity(for: url, relativePath: rel)
            let bm = try explicitBM ?? ports.bookmarks.bookmark(for: url); try Task.checkCancellation()
            let rec = ScopeRec(.init(rawValue: UUID()), url, item.provedURL ?? PathAuth.resolvedDirectory(url),
                               scope, UUID(), name, 1)
            rec.providerIdentity = rawID.flatMap { $0.isEmpty ? nil : $0 }; rec.mustStop = adm == .started
            rec.bookmark = bm; records[rec.workspaceID] = rec
            if recent { remember(record: rec, bookmark: bm) }; startWatching(rec); return rec.grant
        } catch let dr as IOSDrainingCoordinationFailure {
            throw dr.isCancellation ? CancellationError() : WSErr.coordinationFailed
        } catch { if adm == .started { ports.scope.end(url: url) }; throw error }
    }

    func matchingRecord(_ ctx: PreviewAssetAccessContext) -> ScopeRec? {
        guard let rec = liveRecord(.init(rawValue: ctx.grantIdentity), ctx.accessGeneration),
              rec.rootToken == ctx.rootToken, PathAuth.sameFile(rec.rootURL, ctx.allowedRoot) else { return nil }
        return rec
    }

    func record(for lease: Lease) throws -> ScopeRec {
        guard !lease.isReleased, let rec = records[lease.grant.workspaceID],
              rec.generation == lease.grant.accessGeneration else { throw WSErr.grantChanged }
        guard !rec.stopped else { throw WSErr.permissionDenied }; return rec
    }

    func issueTicket(_ rec: ScopeRec, opID: UUID = UUID(), reqID: UUID? = nil) -> Ticket {
        if let reqID { rec.latestRequestID = reqID }; rec.operationCount += 1
        return .init(wid: rec.workspaceID, gen: rec.generation, tok: rec.rootToken, opID: opID, reqID: reqID)
    }

    func admit(_ loc: FileLoc, lease: Lease, opID: UUID, reqID: UUID? = nil) throws -> Adm {
        let rec = try record(for: lease)
        if loc.workspaceID != rec.workspaceID { throw WSErr.outsideGrant }
        if loc.accessGeneration != rec.generation { throw WSErr.grantChanged }
        try authorize(loc, record: rec)
        return admission(ticket: issueTicket(rec, opID: opID, reqID: reqID), grant: lease.grant)
    }

    func authorize(_ loc: FileLoc, record: ScopeRec) throws {
        guard loc.fileURL.isFileURL else { throw WSErr.invalidPath }
        if record.scope == .singleFile {
            guard PathAuth.sameFile(record.rootURL, loc.fileURL) else { throw WSErr.outsideGrant }
            guard WorkspaceRelativePath(spelling: loc.relativePath) != nil else { throw WSErr.invalidPath }
            let exp = WorkspaceRelativePath(spelling: record.displayName) != nil ? record.displayName : "file"
            guard loc.relativePath.utf8.elementsEqual(exp.utf8) else { throw WSErr.outsideGrant }; return
        }
        if !PathAuth.directoryContains(root: record.rootURL, file: loc.fileURL, relativePath: loc.relativePath) {
            throw WSErr.outsideGrant
        }
    }

    func accept(_ ticket: Ticket) throws -> ScopeRec {
        guard let rec = records[ticket.wid], ticket.gen == rec.generation, ticket.tok == rec.rootToken,
              ticket.reqID == nil || rec.latestRequestID == ticket.reqID else { throw WSErr.grantChanged }
        return rec
    }

    func finish(_ ticket: Ticket) {
        guard let rec = records[ticket.wid] else { return }
        if rec.operationCount > 0 { rec.operationCount -= 1 }; stopIfIdle(rec)
    }

    func retainOperation(workspaceID: WSID) -> Ticket? {
        guard let rec = records[workspaceID], !rec.stopped else { return nil }; return issueTicket(rec)
    }

    func stopIfIdle(_ rec: ScopeRec) {
        guard rec.revoked, rec.consumerCount == 0, rec.operationCount == 0, !rec.stopped else { return }
        rec.stopped = true; rec.cancelRefreshes()
        rec.latestSnapshot = nil; rec.expansion = nil; rec.latestRequestID = nil; rec.bookmark = nil
        ports.watcher.stop(identity: rec.workspaceID); if rec.mustStop { ports.scope.end(url: rec.rootURL) }
        stoppedRecordOrder.append(rec.workspaceID)
        while stoppedRecordOrder.count > Self.maxStoppedRecords {
            let evicted = stoppedRecordOrder.removeFirst()
            if records[evicted]?.stopped == true { records[evicted] = nil }
        }
    }
}

@MainActor
final class IOSRetainedAccessLease: IOSWorkspaceAccessLease {
    let grant: WSGrant
    private(set) var isReleased = false
    private(set) weak var accessService: IOSWorkspaceAccessService?

    init(grant: WSGrant, service: IOSWorkspaceAccessService) {
        self.grant = grant; accessService = service
    }

    func release() {
        guard !isReleased else { return }; isReleased = true
        guard let svc = accessService, let rec = svc.records[grant.workspaceID] else { return }
        if rec.consumerCount > 0 { rec.consumerCount -= 1 }; svc.stopIfIdle(rec)
    }

    func authorizesCapturedGeneration() -> Bool {
        !isReleased && (accessService?.liveRecord(grant.workspaceID, grant.accessGeneration) != nil)
    }
}
