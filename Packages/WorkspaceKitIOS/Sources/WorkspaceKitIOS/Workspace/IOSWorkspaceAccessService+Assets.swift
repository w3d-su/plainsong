import Foundation
import WorkspaceCore

private struct IOSStageLeaseHandoff: Error { let failure: StageErr }
private enum IOSRemoveResult: Sendable { case removed, drained(WSErr), failed(WSErr) }

extension IOSWorkspaceAccessService: IOSWorkspaceAssetWriting {
    public nonisolated func stage(
        _ req: IOSImageAssetRequest, grant: IOSWorkspaceGrant
    ) async throws -> IOSStagedImageAsset {
        try Task.checkCancellation()
        guard grant.scope == .directory else { throw StageErr.failed(.requiresDirectoryGrant) }
        guard PathAuth.isValidImageContentType(req.contentType) else { throw StageErr.failed(.unsupportedType) }
        let lease: IOSRetainedAccessLease = try await MainActor.run {
            let acq = try acquireLease(for: grant)
            guard let ret = acq as? IOSRetainedAccessLease
            else { acq.release(); throw StageErr.failed(.permissionDenied) }
            return ret
        }
        let token = UUID()
        do {
            let asset = try await stageAndVerify(req, grant, lease, token)
            await MainActor.run { lease.release() }; return asset
        } catch let handoff as IOSStageLeaseHandoff { throw handoff.failure } catch is CancellationError {
            let retained = await Task { () async -> IOSAssetRecoveryReceipt? in
                guard let own = await MainActor.run(body: { self.ownedAssets[token] }) else { return nil }
                let loc = FileLoc.make(grant.workspaceID, gen: grant.accessGeneration,
                                       rel: own.rel, url: own.url, id: own.id)
                let asset = StagedAsset(operationID: req.operationID, targetLocation: loc, relativePath: own.rel,
                                        ownedFileIdentity: .init(rawValue: own.id ?? Data()), ownershipToken: token)
                if case let .retained(rec) = await self.performRollback(asset) { return rec }; return nil
            }.value
            await MainActor.run { lease.release() }
            if let retained { throw StageErr.retained(retained) }; throw CancellationError()
        } catch {
            await MainActor.run { lease.release() }; throw (error as? StageErr) ?? .failed(FailMap.map(error))
        }
    }

    public nonisolated func validate(_ asset: IOSStagedImageAsset) async throws {
        try Task.checkCancellation()
        let owned = try await MainActor.run { () throws -> IOSOwnedAssetRecord in
            guard let rec = ownedAssets[asset.ownershipToken], rec.op == asset.operationID,
                  rec.rel == asset.targetLocation.relativePath else { throw WSErr.indeterminate }
            guard !rec.removed else { throw WSErr.notFound }; return rec
        }
        let loc = asset.targetLocation, ticket = await MainActor.run { retainOperation(workspaceID: loc.workspaceID) }
        let item: FileItem
        do {
            item = try await boundedMeta(url: loc.fileURL, rel: loc.relativePath, root: owned.root) { _ in
                if let ticket { await MainActor.run { self.finish(ticket) } }
            }
            if let ticket { await MainActor.run { finish(ticket) } }
        } catch let dr as IOSDrainingCoordinationFailure {
            throw dr.isCancellation ? CancellationError() : WSErr.coordinationFailed
        } catch {
            if let ticket { await MainActor.run { finish(ticket) } }; throw error
        }
        try Self.verifyAssetItem(item, expectedID: asset.ownedFileIdentity.rawValue, expectedSize: owned.size)
    }

    public nonisolated func commit(_ asset: IOSStagedImageAsset) async -> IOSAssetCommitOutcome {
        await MainActor.run {
            let tok = asset.ownershipToken
            guard var own = ownedAssets[tok], own.op == asset.operationID else {
                return .retained(asset.receipt(.indeterminate))
            }
            if own.removed { return .retained(asset.receipt(.notFound)) }
            own.committed = true; ownedAssets[tok] = own; recordSettledAsset(tok); return .committed
        }
    }

    public nonisolated func rollback(_ asset: IOSStagedImageAsset) async -> IOSAssetRollbackOutcome {
        Task.isCancelled ? await Task { await self.performRollback(asset) }.value : await performRollback(asset)
    }

    func performRollback(_ asset: StagedAsset) async -> IOSAssetRollbackOutcome {
        let tok = asset.ownershipToken
        guard let own = ownedAssets[tok], own.op == asset.operationID, !own.committed,
              own.rel == asset.targetLocation.relativePath else { return .retained(asset.receipt(.indeterminate)) }
        if own.removed { return .removed }
        guard let id = own.id else { return .retained(asset.receipt(.indeterminate)) }
        let ticket = retainOperation(workspaceID: asset.targetLocation.workspaceID)
        let res = await raceRemoveOwned(own.url, own.rel, own.root, id) { ok in
            await MainActor.run {
                if ok { self.recordSettledAsset(tok, removed: true) }; if let ticket { self.finish(ticket) }
            }
        }
        switch res {
        case .removed: recordSettledAsset(tok, removed: true); if let ticket { finish(ticket) }; return .removed
        case let .drained(reason): return .retained(asset.receipt(reason))
        case let .failed(reason): if let ticket { finish(ticket) }; return .retained(asset.receipt(reason))
        }
    }
}

extension IOSWorkspaceAccessService {
    func throwUnpublishedOrClean(
        _ leaf: IOSPersistedLeaf, _ ctx: Adm, _ opID: UUID, _ reason: WSErr
    ) async throws -> Never {
        let outcome: IOSRemoveResult = if let id = leaf.providerIdentity {
            await raceRemoveOwned(leaf.url, leaf.relativePath, leaf.root, id) { _ in
                await MainActor.run { self.persistedLeaves[ctx.ticket.opID] = nil; self.finish(ctx.ticket) }
            }
        } else { .failed(.indeterminate) }
        if case .drained = outcome {} else { persistedLeaves[opID] = nil; finish(ctx.ticket) }
        if case .removed = outcome { throw reason }
        throw IOSUnpublishedLeaf(op: opID, wid: ctx.ticket.wid, gen: ctx.ticket.gen, leaf: leaf, why: reason)
    }

    private func raceRemoveOwned(
        _ url: URL, _ rel: String, _ root: URL, _ id: Data, onDrain: @escaping @Sendable (Bool) async -> Void
    ) async -> IOSRemoveResult {
        let (timeout, files) = (ports.coordinationTimeoutNanoseconds, ports.files)
        do {
            try await CoordIO.raceDrained(
                timeoutNanoseconds: timeout,
                onDrain: { res in
                    if case let .failure(err) = res { await onDrain((err as? WSErr) == .notFound) } else {
                        await onDrain(true)
                    }
                },
                body: { try await files.removeIfOwned(url: url, relativePath: rel, root: root, providerIdentity: id) }
            )
            return .removed
        } catch let fail as WSErr where fail == .notFound {
            return .removed
        } catch let dr as IOSDrainingCoordinationFailure {
            return .drained(dr.isCancellation ? .unavailable : .coordinationFailed)
        } catch { return .failed(FailMap.map(error)) }
    }

    func settleLateCreate(
        _ res: Result<FileItem, Error>, _ ctx: Adm, _ loc: FileLoc, _ bytes: Int, _ opID: UUID
    ) async {
        let leaf: IOSPersistedLeaf
        switch res {
        case let .success(item):
            leaf = .init(url: item.url, relativePath: loc.relativePath, byteCount: bytes,
                         providerIdentity: item.providerIdentity, root: ctx.rootURL)
        case let .failure(err as IOSFilePersistedButUnreadable): var rec = err.leaf; rec.root = ctx.rootURL; leaf = rec
        default: finish(ctx.ticket); return
        }
        persistedLeaves[opID] = leaf
        if let id = leaf.providerIdentity {
            try? await ctx.files.removeIfOwned(url: leaf.url, relativePath: leaf.relativePath,
                                               root: leaf.root, providerIdentity: id)
        }
        persistedLeaves[opID] = nil; finish(ctx.ticket)
    }

    private nonisolated func stageAndVerify(
        _ req: AssetReq, _ grant: WSGrant, _ lease: IOSRetainedAccessLease, _ token: UUID
    ) async throws -> StagedAsset {
        guard req.destination.workspaceID == grant.workspaceID,
              req.destination.accessGeneration == grant.accessGeneration else { throw StageErr.failed(.grantChanged) }
        let written = try await createUniquedAssetLeaf(req, grant, lease), loc = written.leaf.location
        let asset = StagedAsset(operationID: req.operationID, targetLocation: loc, relativePath: written.mdRel,
                                ownedFileIdentity: written.leaf.resourceID, ownershipToken: token)
        await MainActor.run {
            ownedAssets[token] = .init(op: req.operationID, tok: token, rel: loc.relativePath, url: loc.fileURL,
                                       root: grant.rootURL, id: loc.resourceID?.rawValue, size: req.bytes.count)
        }
        do {
            try Task.checkCancellation(); let item: FileItem
            do {
                item = try await boundedMeta(url: loc.fileURL, rel: loc.relativePath, root: grant.rootURL) { _ in
                    _ = await self.performRollback(asset); await MainActor.run { lease.release() }
                }
            } catch let dr as IOSDrainingCoordinationFailure {
                let why: WSErr = dr.isCancellation ? .unavailable : .coordinationFailed
                throw IOSStageLeaseHandoff(failure: .retained(asset.receipt(why)))
            }
            try Self.verifyAssetItem(item, expectedID: asset.ownedFileIdentity.rawValue, expectedSize: req.bytes.count)
            try await MainActor.run {
                guard liveRecord(grant.workspaceID, grant.accessGeneration) != nil else { throw WSErr.grantChanged }
                if let confirmedID = item.providerIdentity { ownedAssets[token]?.id = confirmedID }
            }
            return asset
        } catch let err where err is IOSStageLeaseHandoff || err is CancellationError { throw err } catch {
            switch await rollback(asset) {
            case .removed: throw StageErr.failed(FailMap.map(error))
            case let .retained(rec): throw StageErr.retained(rec)
            }
        }
    }

    private nonisolated func createUniquedAssetLeaf(
        _ req: AssetReq, _ grant: WSGrant, _ lease: IOSRetainedAccessLease
    ) async throws -> (leaf: IOSCreatedLeaf, mdRel: String) {
        let folder = await MainActor.run { assetDirectoryName }
        func paths(_ existing: String? = nil) -> (rootRelative: String, markdownRelative: String)? {
            PathAuth.uniquedAssetPaths(documentRelativePath: req.destination.relativePath,
                                       preferredFilename: req.preferredFilename, operationID: req.operationID,
                                       exists: { existing == $0 }, assetFolder: folder)
        }
        func write(_ rel: String) async throws -> IOSCreatedLeaf {
            let url = await MainActor.run {
                self.records[grant.workspaceID].map {
                    $0.scope == .singleFile ? $0.rootURL : PathAuth.childURL(root: $0.rootURL, relative: rel)
                } ?? grant.rootURL
            }
            let loc = FileLoc.make(grant.workspaceID, gen: grant.accessGeneration, rel: rel, url: url)
            return try await createNewLeaf(at: loc, data: req.bytes, lease: lease, operationID: req.operationID)
        }
        guard let initial = paths() else { throw StageErr.failed(.invalidPath) }
        do {
            return try await (write(initial.rootRelative), initial.markdownRelative)
        } catch let fail as WSErr where fail == .alreadyExists {
            guard let retry = paths(initial.rootRelative), retry.rootRelative != initial.rootRelative
            else { throw StageErr.failed(.alreadyExists) }
            return try await (write(retry.rootRelative), retry.markdownRelative)
        } catch let unpub as IOSUnpublishedLeaf {
            let loc = FileLoc.make(unpub.wid, gen: unpub.gen, rel: unpub.leaf.relativePath,
                                   url: unpub.leaf.url, id: unpub.leaf.providerIdentity)
            throw StageErr.retained(.init(operationID: unpub.op, targetLocation: loc,
                                          ownershipToken: UUID(), reason: unpub.why))
        } catch is CancellationError { throw CancellationError() } catch {
            throw (error as? StageErr) ?? .failed(FailMap.map(error))
        }
    }

    private func recordSettledAsset(_ token: UUID, removed: Bool = false) {
        if removed { ownedAssets[token]?.removed = true }; settledAssetOrder.append(token)
        while settledAssetOrder.count > Self.maxSettledOwnedAssets {
            let evicted = settledAssetOrder.removeFirst()
            if let owned = ownedAssets[evicted], owned.committed || owned.removed { ownedAssets[evicted] = nil }
        }
    }

    private nonisolated static func verifyAssetItem(_ item: FileItem, expectedID: Data, expectedSize: Int) throws {
        guard !item.isSymlink, !item.isDirectory else { throw WSErr.invalidPath }
        guard item.providerIdentity.map({ $0 == expectedID }) ?? true,
              item.fileSize.map({ $0 == expectedSize }) ?? true else { throw WSErr.indeterminate }
    }

    func startWatching(_ rec: ScopeRec) {
        let (id, gen, tok) = (rec.workspaceID, rec.generation, rec.rootToken)
        ports.watcher.start(root: rec.rootURL, identity: id) { [weak self] notice in
            let queued = IOSQueuedWorkspaceNotice(workspaceID: id, generation: gen, rootToken: tok, notice: notice)
            Task { @MainActor in self?.ingest(queued) }
        }
    }

    func ingest(_ notice: IOSQueuedWorkspaceNotice) {
        pendingNotices[notice.key] = notice; guard !noticeFlushScheduled else { return }
        noticeFlushScheduled = true; Task { @MainActor in self.flushNotices() }
    }

    func flushNotices() {
        noticeFlushScheduled = false
        let ordered = pendingNotices.values.sorted { lhs, rhs in
            let ((lk, lp), (rk, rp)) = (lhs.notice.kindAndPath, rhs.notice.kindAndPath)
            let (lPri, rPri) = (lk <= 1 ? 0 : lk - 1, rk <= 1 ? 0 : rk - 1)
            if lPri != rPri { return lPri < rPri }
            if let lp, let rp { return lp < rp }
            return lhs.workspaceID.rawValue.uuidString < rhs.workspaceID.rawValue.uuidString
        }
        pendingNotices.removeAll(); ordered.forEach(report)
    }

    func report(_ queued: IOSQueuedWorkspaceNotice) {
        guard let rec = records[queued.workspaceID], !rec.stopped,
              rec.generation == queued.generation, rec.rootToken == queued.rootToken else { return }
        let wid = rec.workspaceID
        switch queued.notice {
        case .rootChanged: scheduleDebouncedRefresh(rec)
        case .rootDeleted: _ = invalidate(wid); observations.emit(.unavailable(workspaceID: wid, reason: .notFound))
        case .rootMoved:
            if let bm = rec.bookmark { markUnusableBookmark(bm, after: WSErr.permissionDenied) }
            _ = invalidate(wid); observations.emit(.unavailable(workspaceID: wid, reason: .grantChanged))
        case .offlineRoot: observations.emit(.unavailable(workspaceID: wid, reason: .offline))
        case let .changed(path), let .deleted(path), let .availability(path, _): emitChild(path, rec)
        case let .moved(from, dst): emitChild(from, rec); emitChild(dst, rec)
        }
    }

    private func emitChild(_ rel: String, _ rec: ScopeRec) {
        let loc: FileLoc?
        if rec.scope == .singleFile {
            let last = PathAuth.lastComponent(rec.rootURL.path(percentEncoded: false))
            loc = (rel == last || rel == rec.displayName) && WorkspaceRelativePath(spelling: rec.displayName) != nil
                ? .make(rec.workspaceID, gen: rec.generation, rel: rec.displayName,
                        url: rec.rootURL, id: rec.providerIdentity) : nil
        } else if WorkspaceRelativePath(spelling: rel) != nil {
            let resolved = PathAuth.childURL(root: rec.rootURL, relative: rel)
            loc = PathAuth.directoryContains(root: rec.rootURL, file: resolved, relativePath: rel)
                ? .make(rec.workspaceID, gen: rec.generation, rel: rel, url: resolved) : nil
        } else { loc = nil }
        if let loc { observations.emit(.resourceChanged(loc)) }
    }

    func scheduleDebouncedRefresh(_ rec: ScopeRec) {
        if rec.scope == .singleFile { emitChild(rec.displayName, rec); return }
        let now = ContinuousClock.now, first = rec.firstPendingRefreshAt ?? now; rec.firstPendingRefreshAt = first
        let maxWait = Duration.nanoseconds(Int64(ports.watcherMaxDelayNanoseconds)) - first.duration(to: now)
        let wait = min(Duration.nanoseconds(Int64(ports.watcherDebounceNanoseconds)), max(.zero, maxWait))
        rec.refreshDebounceTask?.cancel(); let (wid, gen) = (rec.workspaceID, rec.generation)
        rec.refreshDebounceTask = Task { @MainActor [weak self] in
            if wait > .zero { try? await Task.sleep(for: wait) }
            guard !Task.isCancelled, let self, let live = liveRecord(wid, gen) else { return }
            live.refreshDebounceTask = nil; live.firstPendingRefreshAt = nil; live.activeRefreshTask?.cancel()
            let grant = live.grant
            live.activeRefreshTask = Task { @MainActor [weak self] in await self?.refreshRoot(grant) }
        }
    }

    func refreshRoot(_ grant: IOSWorkspaceGrant) async {
        let reqID = UUID()
        do { _ = try await refresh(grant, requestID: reqID) } catch {
            guard !(error is CancellationError), !Task.isCancelled else { return }
            let fail = FailMap.map(error)
            guard fail != .grantChanged, let cur = liveRecord(grant.workspaceID, grant.accessGeneration),
                  cur.latestRequestID == reqID else { return }
            observations.emit(.unavailable(workspaceID: grant.workspaceID, reason: fail))
        }
    }

    public nonisolated func events(
        for grant: IOSWorkspaceGrant, lease: any IOSWorkspaceAccessLease
    ) async -> AsyncStream<IOSWorkspaceEvent> {
        await MainActor.run {
            AsyncStream { cont in
                guard (try? record(for: lease)) != nil else { cont.finish(); return }
                let (wid, gen) = (grant.workspaceID, grant.accessGeneration)
                nonisolated(unsafe) let obs = observe { event in
                    switch event {
                    case let .snapshotChanged(sp)
                        where sp.workspaceID == wid && sp.accessGeneration == gen: cont.yield(event)
                    case let .invalidated(id, _) where id == wid,
                         let .unavailable(id, _) where id == wid: cont.yield(event)
                    case let .resourceChanged(lc)
                        where lc.workspaceID == wid && lc.accessGeneration == gen: cont.yield(event)
                    default: break
                    }
                }
                cont.onTermination = { _ in Task { @MainActor in obs.cancel() } }
            }
        }
    }
}

private extension IOSStagedImageAsset {
    func receipt(_ reason: WSErr) -> IOSAssetRecoveryReceipt {
        .init(operationID: operationID, targetLocation: targetLocation, ownershipToken: ownershipToken, reason: reason)
    }
}
