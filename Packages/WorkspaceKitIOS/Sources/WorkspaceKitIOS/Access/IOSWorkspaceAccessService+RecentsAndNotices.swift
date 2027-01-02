import Foundation
import WorkspaceCore

public extension IOSWorkspaceAccessService {
    func recentItems() -> [IOSRecentWorkspaceItem] {
        ports.recents.load().map(\.item)
    }

    func removeRecent(recordID: UUID) {
        recentRestoreRequests[recordID] = nil
        mutateRecents { items in
            let before = items.count
            items.removeAll { $0.recordID == recordID }
            return items.count != before
        }
    }

    /// The UI supplies only this opaque ID. Bookmark bytes and the captured scope
    /// stay inside this service; a display name never becomes a file URL.
    func restoreRecent(recordID: UUID) async throws -> IOSWorkspaceGrant {
        try Task.checkCancellation()
        guard let captured = ports.recents.load().first(where: { $0.recordID == recordID }) else {
            throw IOSWorkspaceFailure.notFound
        }
        guard captured.status == .available else { throw IOSWorkspaceFailure.permissionDenied }
        guard recentRestoreRequests[recordID] == nil else { throw IOSWorkspaceFailure.unavailable }
        let requestID = UUID()
        recentRestoreRequests[recordID] = requestID
        defer { if recentRestoreRequests[recordID] == requestID { recentRestoreRequests[recordID] = nil } }
        let grant = try await restoreRecordedGrant(captured)
        return try completeRecentRestore(grant, captured: captured, requestID: requestID)
    }

    private func restoreRecordedGrant(_ captured: IOSStoredRecentWorkspace) async throws -> IOSWorkspaceGrant {
        do {
            return try await restore(bookmark: captured.bookmark, scope: captured.scope)
        } catch {
            if let failure = error as? IOSWorkspaceFailure,
               [.permissionDenied, .notFound, .invalidPath, .outsideGrant].contains(failure)
            {
                mutateRecents { items in
                    guard let idx = items.firstIndex(where: { $0.recordID == captured.recordID }),
                          items[idx].status != .needsReselection
                    else { return false }
                    items[idx].status = .needsReselection
                    return true
                }
            }
            throw error
        }
    }

    private func completeRecentRestore(
        _ grant: IOSWorkspaceGrant, captured: IOSStoredRecentWorkspace, requestID: UUID
    ) throws -> IOSWorkspaceGrant {
        let recordID = captured.recordID
        guard let record = records[grant.workspaceID], let rememberedID = record.recentRecordID else {
            _ = invalidate(grant.workspaceID)
            throw IOSWorkspaceFailure.grantChanged
        }
        let stillRequested = recentRestoreRequests[recordID] == requestID
        let cancelled = Task.isCancelled
        mutateRecents { items in
            let remembered = items.first { $0.recordID == rememberedID }
            items.removeAll { $0.recordID == rememberedID || $0.recordID == recordID }
            if stillRequested {
                // `remember` may deduplicate by provider identity. Preserve the row's
                // ID on success, or its captured metadata if cancellation drained.
                var retained = cancelled ? captured : (remembered ?? captured)
                retained.recordID = recordID
                items.insert(retained, at: 0)
            }
            if items.count > maximumRecentItems { items.removeLast(items.count - maximumRecentItems) }
            return true
        }
        record.recentRecordID = stillRequested ? recordID : nil
        guard stillRequested, !cancelled else {
            _ = invalidate(grant.workspaceID)
            if cancelled { throw CancellationError() }
            throw IOSWorkspaceFailure.notFound
        }
        return grant
    }
}

extension IOSWorkspaceAccessService {
    func fileURL(record: IOSWorkspaceScopeRecord, relativePath: String) -> URL {
        record.scope == .singleFile
            ? record.rootURL
            : IOSWorkspacePathAuthority.fileURL(
                path: IOSWorkspacePathAuthority.joined(root: record.rootURL, relativePath: relativePath)
            )
    }

    func mutateRecents(_ update: (inout [IOSStoredRecentWorkspace]) -> Bool) {
        var items = ports.recents.load()
        if update(&items) { ports.recents.save(items) }
    }

    func remember(record: IOSWorkspaceScopeRecord, bookmark: Data) {
        mutateRecents { items in
            let restoringID = items.first {
                recentRestoreRequests[$0.recordID] != nil && $0.bookmark == bookmark && $0.scope == record.scope
            }?.recordID
            let matchingIDs = Set(items.filter { matchesRecent($0, record: record) }.map(\.recordID))
            let recentID = restoringID ?? items.first { matchingIDs.contains($0.recordID) }?.recordID ?? UUID()
            items.removeAll { $0.recordID == recentID || matchingIDs.contains($0.recordID) }
            record.recentRecordID = recentID
            items.insert(
                IOSStoredRecentWorkspace(
                    recordID: recentID, displayName: record.displayName, scope: record.scope,
                    openedAt: ports.clock(), providerIdentity: record.providerIdentity,
                    status: .available, bookmark: bookmark,
                    metadataPath: Data(IOSWorkspacePathAuthority.pathBytes(record.rootURL))
                ),
                at: 0
            )
            if items.count > maximumRecentItems { items.removeLast(items.count - maximumRecentItems) }
            return true
        }
    }

    /// List identity is not access authority. In particular, a known path does
    /// not permit restore without resolving the stored bookmark and a fresh grant.
    func matchesRecent(_ item: IOSStoredRecentWorkspace, record: IOSWorkspaceScopeRecord) -> Bool {
        guard item.scope == record.scope else { return false }
        if let identity = record.providerIdentity, item.providerIdentity == identity { return true }
        let selectedPath = Data(IOSWorkspacePathAuthority.pathBytes(record.rootURL))
        if let path = item.metadataPath { return path == selectedPath }
        // Legacy stores contain only bookmarks. Resolution here supplies metadata
        // for deduplication; it does not start a scope or create an access record.
        guard let resolution = try? ports.bookmarks.resolve(item.bookmark),
              resolution.failure == nil, let url = resolution.url, url.isFileURL
        else { return false }
        return Data(IOSWorkspacePathAuthority.pathBytes(url)) == selectedPath
    }

    func markBookmark(_ bookmark: Data, status: IOSRecentWorkspaceStatus) {
        mutateRecents { items in
            var changed = false
            for idx in items.indices where items[idx].bookmark == bookmark && items[idx].status != status {
                items[idx].status = status
                changed = true
            }
            return changed
        }
    }

    func markUnusableBookmark(_ bookmark: Data, after error: Error) {
        guard !(error is CancellationError) else { return }
        switch IOSWorkspaceFailureMapping.map(error) {
        case .permissionDenied, .invalidPath, .outsideGrant, .requiresDirectoryGrant, .notFound:
            markBookmark(bookmark, status: .needsReselection)
        default: break
        }
    }

    func replaceBookmark(_ bookmark: Data, with refreshed: Data) {
        mutateRecents { items in
            var changed = false
            for idx in items.indices where items[idx].bookmark == bookmark {
                items[idx].bookmark = refreshed
                items[idx].status = .available
                items[idx].openedAt = ports.clock()
                changed = true
            }
            return changed
        }
    }

    func startWatching(_ record: IOSWorkspaceScopeRecord) {
        let (identity, generation, rootToken) = (record.workspaceID, record.generation, record.rootToken)
        ports.watcher.start(root: record.rootURL, identity: identity) { [weak self] notice in
            let queued = IOSQueuedWorkspaceNotice(
                workspaceID: identity, generation: generation, rootToken: rootToken, notice: notice
            )
            Task { @MainActor in self?.ingest(queued) }
        }
    }

    func ingest(_ notice: IOSQueuedWorkspaceNotice) {
        pendingNotices[notice.coalesceKey] = notice
        guard !noticeFlushScheduled else { return }
        noticeFlushScheduled = true
        Task { @MainActor in self.flushNotices() }
    }

    /// Deterministic flush: root revocations first, then root offline/change, then child notices in byte order.
    func flushNotices() {
        noticeFlushScheduled = false
        let ordered = pendingNotices.values.sorted { lhs, rhs in
            let leftPriority = lhs.notice.coalesceKey.flushPriority
            let rightPriority = rhs.notice.coalesceKey.flushPriority
            if leftPriority != rightPriority { return leftPriority < rightPriority }
            if case let .relativePath(leftKey) = lhs.notice.coalesceKey,
               case let .relativePath(rightKey) = rhs.notice.coalesceKey
            {
                return leftKey < rightKey
            }
            return lhs.workspaceID.rawValue.uuidString < rhs.workspaceID.rawValue.uuidString
        }
        pendingNotices.removeAll()
        for notice in ordered {
            report(notice)
        }
    }

    func report(_ queued: IOSQueuedWorkspaceNotice) {
        guard let record = records[queued.workspaceID], !record.stopped,
              record.generation == queued.generation, record.rootToken == queued.rootToken
        else { return }
        switch queued.notice {
        case .rootChanged:
            scheduleDebouncedRefresh(record)
        case .rootDeleted:
            _ = invalidate(record.workspaceID)
            publish(.unavailable(workspaceID: record.workspaceID, reason: .notFound))
        case .rootMoved:
            if let bookmark = record.bookmark { markBookmark(bookmark, status: .needsReselection) }
            _ = invalidate(record.workspaceID)
            publish(.unavailable(workspaceID: record.workspaceID, reason: .grantChanged))
        case .offlineRoot:
            publish(.unavailable(workspaceID: record.workspaceID, reason: .offline))
        case let .changed(path), let .deleted(path), let .availability(path, _):
            emitChildChange(path, record: record)
        case let .moved(from, destination):
            emitChildChange(from, record: record)
            emitChildChange(destination, record: record)
        }
    }

    private func emitChildChange(_ path: String, record: IOSWorkspaceScopeRecord) {
        if let location = reportLocation(path, record: record) { publish(.resourceChanged(location)) }
    }

    func scheduleDebouncedRefresh(_ record: IOSWorkspaceScopeRecord) {
        if record.scope == .singleFile {
            emitChildChange(record.displayName, record: record)
            return
        }
        let now = ContinuousClock.now
        let firstPending = record.firstPendingRefreshAt ?? now
        record.firstPendingRefreshAt = firstPending
        let maxDelay = Duration.nanoseconds(Int64(ports.watcherMaxDelayNanoseconds))
        let waitDuration = min(
            Duration.nanoseconds(Int64(ports.watcherDebounceNanoseconds)),
            max(.zero, maxDelay - firstPending.duration(to: now))
        )
        record.refreshDebounceTask?.cancel()
        let (workspaceID, generation) = (record.workspaceID, record.generation)
        record.refreshDebounceTask = Task { @MainActor [weak self] in
            if waitDuration > .zero { try? await Task.sleep(for: waitDuration) }
            guard !Task.isCancelled, let self, let live = records[workspaceID],
                  !live.revoked, !live.stopped, live.generation == generation
            else { return }
            live.refreshDebounceTask = nil
            live.firstPendingRefreshAt = nil
            live.activeRefreshTask?.cancel()
            let grant = live.grant
            live.activeRefreshTask = Task { @MainActor [weak self] in await self?.refreshRoot(grant) }
        }
    }

    func refreshRoot(_ grant: IOSWorkspaceGrant) async {
        let requestID = UUID()
        do {
            _ = try await refresh(grant, requestID: requestID)
        } catch {
            guard !(error is CancellationError), !Task.isCancelled else { return }
            let failure = IOSWorkspaceFailureMapping.map(error)
            guard failure != .grantChanged,
                  let record = records[grant.workspaceID], !record.revoked, !record.stopped,
                  record.generation == grant.accessGeneration, record.latestRequestID == requestID
            else { return }
            publish(.unavailable(workspaceID: grant.workspaceID, reason: failure))
        }
    }

    public nonisolated func events(
        for grant: IOSWorkspaceGrant, lease: any IOSWorkspaceAccessLease
    ) async -> AsyncStream<IOSWorkspaceEvent> {
        await MainActor.run {
            AsyncStream { continuation in
                guard (try? record(for: lease)) != nil else {
                    continuation.finish()
                    return
                }
                let observation = IOSObservationHandle<IOSWorkspaceEvent> { event in
                    if Self.eventMatches(event, grant: grant) { continuation.yield(event) }
                }
                let token = observation.token
                observations.append((token, observation))
                continuation.onTermination = { _ in
                    Task { @MainActor in
                        observation.cancel()
                        self.observations.removeAll { $0.0 == token }
                    }
                }
            }
        }
    }

    private static func eventMatches(_ event: IOSWorkspaceEvent, grant: IOSWorkspaceGrant) -> Bool {
        switch event {
        case let .snapshotChanged(snapshot):
            snapshot.workspaceID == grant.workspaceID && snapshot.accessGeneration == grant.accessGeneration
        case let .invalidated(workspaceID, _), let .unavailable(workspaceID, _):
            workspaceID == grant.workspaceID
        case let .resourceChanged(location):
            location.workspaceID == grant.workspaceID && location.accessGeneration == grant.accessGeneration
        }
    }

    func reportLocation(_ relativePath: String, record: IOSWorkspaceScopeRecord) -> IOSFileLocation? {
        if record.scope == .singleFile {
            guard relativePath == IOSWorkspacePathAuthority.lastComponent(record.rootURL.path(percentEncoded: false))
                || relativePath == record.displayName,
                WorkspaceRelativePath(spelling: record.displayName) != nil
            else { return nil }
            return IOSFileLocation(
                workspaceID: record.workspaceID, accessGeneration: record.generation,
                relativePath: record.displayName, fileURL: record.rootURL,
                resourceID: record.providerIdentity.map { IOSWorkspaceResourceIdentity(rawValue: $0) }
            )
        }
        guard WorkspaceRelativePath(spelling: relativePath) != nil else { return nil }
        let resolved = fileURL(record: record, relativePath: relativePath)
        guard IOSWorkspacePathAuthority.directoryContains(
            root: record.rootURL, file: resolved, relativePath: relativePath
        ) else { return nil }
        return IOSFileLocation(
            workspaceID: record.workspaceID, accessGeneration: record.generation,
            relativePath: relativePath, fileURL: resolved, resourceID: nil
        )
    }
}
