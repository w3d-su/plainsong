import Foundation
import MarkdownCore
import PreviewKitContracts
import WorkspaceCore

extension IOSWorkspaceAccessService: IOSCoordinatedFileAccess {
    public nonisolated func read(
        _ location: IOSFileLocation, lease: any IOSWorkspaceAccessLease, operationID: UUID, maximumByteCount: Int
    ) async throws -> IOSCoordinatedRead {
        try await readCoordinated(location, lease, operationID, maximumByteCount).read
    }

    public nonisolated func createNewLeaf(
        at loc: IOSFileLocation, data: Data, lease: any IOSWorkspaceAccessLease, operationID: UUID
    ) async throws -> IOSCreatedLeaf {
        try Task.checkCancellation(); let ctx = try await admit(loc, lease: lease, opID: operationID)
        do {
            let created = try await CoordIO.raceDrained(
                timeoutNanoseconds: ctx.timeout,
                onDrain: { await self.settleLateCreate($0, ctx, loc, data.count, operationID) },
                body: { try await ctx.files.createFile(url: loc.fileURL, relativePath: loc.relativePath,
                                                       data: data, root: ctx.rootURL) }
            )
            let leaf = IOSPersistedLeaf(url: created.url, relativePath: loc.relativePath, byteCount: data.count,
                                        providerIdentity: created.providerIdentity, root: ctx.rootURL)
            let (wid, gen) = try await MainActor.run { () throws -> (WSID, UInt64) in
                persistedLeaves[operationID] = leaf; let rec = try accept(ctx.ticket)
                persistedLeaves[operationID] = nil; finish(ctx.ticket); return (rec.workspaceID, rec.generation)
            }
            var fallback = Data([0x06]); withUnsafeBytes(of: operationID.uuid) { fallback.append(contentsOf: $0) }
            let id = created.providerIdentity
            return .init(operationID: operationID,
                         location: .make(wid, gen: gen, rel: loc.relativePath, url: created.url, id: id),
                         resourceID: .init(rawValue: id ?? fallback))
        } catch { try await handleCreateError(error, ctx, loc, data.count, operationID) }
    }

    private nonisolated func handleCreateError(
        _ err: Error, _ ctx: Adm, _ loc: FileLoc, _ bytes: Int, _ op: UUID
    ) async throws -> Never {
        if let persisted = err as? IOSFilePersistedButUnreadable {
            var leaf = persisted.leaf; leaf.root = ctx.rootURL; await MainActor.run { persistedLeaves[op] = leaf }
            try await throwUnpublishedOrClean(leaf, ctx, op, persisted.reason)
        }
        if let dr = err as? IOSDrainingCoordinationFailure {
            let leaf = IOSPersistedLeaf(url: loc.fileURL, relativePath: loc.relativePath, byteCount: bytes,
                                        providerIdentity: nil, root: ctx.rootURL)
            let why: WSErr = dr.isCancellation ? .unavailable : .coordinationFailed
            throw IOSUnpublishedLeaf(op: op, wid: ctx.ticket.wid, gen: ctx.ticket.gen, leaf: leaf, why: why)
        }
        if let leaf = await MainActor.run(body: { persistedLeaves.removeValue(forKey: op) }) {
            let reason = err is CancellationError ? WSErr.coordinationFailed : FailMap.map(err)
            try await throwUnpublishedOrClean(leaf, ctx, op, reason)
        }
        await MainActor.run { finish(ctx.ticket) }; try FailMap.rethrow(err)
    }

    public nonisolated func directorySnapshot(
        for grant: IOSWorkspaceGrant, lease: any IOSWorkspaceAccessLease, requestID: UUID
    ) async throws -> IOSWorkspaceSnapshot {
        try Task.checkCancellation(); let ctx = try await beginSnapshot(grant, lease, requestID)
        let onOffline: @MainActor (Error) -> Void = { err in
            guard !(err is CancellationError), FailMap.map(err) == .offline, !Task.isCancelled,
                  let rec = try? self.accept(ctx.ticket), !rec.revoked, !rec.stopped else { return }
            self.observations.emit(.unavailable(workspaceID: ctx.ticket.wid, reason: .offline))
        }
        return try await runWithTicket(ctx.ticket, onError: onOffline, body: {
            let snap: IOSWorkspaceSnapshot
            if ctx.scope == .singleFile {
                let rel = WorkspaceRelativePath(spelling: ctx.name) == nil ? "file" : ctx.name
                let item = try await perform(ctx.ticket, ctx.timeout) {
                    try await ctx.files.metadata(url: ctx.rootURL, relativePath: rel, root: ctx.rootURL)
                }
                let finalRel = item.relativePath.isEmpty ? ctx.name : item.relativePath
                guard WorkspaceRelativePath(spelling: finalRel) != nil else { throw WSErr.invalidPath }
                let entry = IOSWorkspaceTreeBuilder.makeEntry(
                    ctx,
                    item,
                    finalRel,
                    IOSWorkspaceTreeBuilder.kind(item),
                    []
                )
                snap = .init(workspaceID: ctx.ticket.wid, accessGeneration: ctx.ticket.gen,
                             requestID: requestID, entries: [entry])
            } else {
                snap = try await IOSWorkspaceTreeBuilder.makeSnapshot(ctx, items: listTree(ctx), requestID: requestID)
            }
            try Task.checkCancellation()
            try await MainActor.run {
                let rec = try accept(ctx.ticket)
                guard snap.workspaceID == rec.workspaceID, snap.accessGeneration == rec.generation,
                      snap.requestID == ctx.ticket.reqID else { throw WSErr.grantChanged }
                if let prev = rec.expansion {
                    let reconciled = WorkspaceSnapshotReconciler.reconcile(previous: prev, snapshot: snap)
                    guard case let .applied(_, state) = reconciled
                    else { throw WSErr.grantChanged }; rec.expansion = state
                }
                rec.latestSnapshot = snap; observations.emit(.snapshotChanged(snap)); finish(ctx.ticket)
            }
            return snap
        })
    }
}

extension IOSWorkspaceAccessService: PreviewAssetReading {
    public nonisolated func read(_ req: PreviewAssetReadRequest) async throws -> PreviewAssetReadResult {
        try Task.checkCancellation(); let (lease, loc) = try await preparePreviewRead(req)
        do {
            let out = try await readCoordinated(loc, lease, req.requestID, req.maximumByteCount)
            try await MainActor.run {
                defer { lease.release() }
                guard matchingRecord(req.access) != nil else { throw PreviewAssetReadFailure.accessChanged }
            }
            return .init(requestID: req.requestID, coordinatedURL: out.url, bytes: out.read.data, access: req.access)
        } catch {
            await MainActor.run { lease.release() }
            if error is PreviewAssetReadFailure || error is CancellationError { throw error }
            let mapped: PreviewAssetReadFailure = switch FailMap.map(error) {
            case .grantChanged: .accessChanged
            case .outsideGrant, .invalidPath: .outsideRoot
            case .tooLarge: .tooLarge
            case .unsupportedType: .unsupportedType
            default: .providerFailed
            }
            throw mapped
        }
    }

    private func preparePreviewRead(_ req: PreviewAssetReadRequest) throws -> (Lease, FileLoc) {
        guard let rec = matchingRecord(req.access) else { throw PreviewAssetReadFailure.accessChanged }
        let lease: Lease
        do { lease = try acquireLease(for: rec.grant) } catch { throw PreviewAssetReadFailure.accessChanged }
        do {
            guard let rel = PathAuth.relativeSpelling(root: rec.rootURL, file: req.resolvedURL)
                ?? PathAuth.relativeSpelling(root: rec.resolvedRootURL, file: req.resolvedURL)
            else { throw PreviewAssetReadFailure.outsideRoot }
            let loc = FileLoc.make(rec.workspaceID, gen: rec.generation, rel: rel,
                                   url: PathAuth.childURL(root: rec.rootURL, relative: rel))
            try authorize(loc, record: rec); return (lease, loc)
        } catch { lease.release(); throw error }
    }
}

extension IOSWorkspaceAccessService {
    nonisolated func runWithTicket<V: Sendable>(
        _ ticket: Ticket, onError: (@MainActor (Error) -> Void)? = nil, body: () async throws -> V
    ) async throws -> V {
        do { return try await body() } catch let dr as IOSDrainingCoordinationFailure {
            throw dr.isCancellation ? CancellationError() : WSErr.coordinationFailed
        } catch { await MainActor.run { finish(ticket); onError?(error) }; try FailMap.rethrow(error) }
    }

    nonisolated func readCoordinated(
        _ loc: FileLoc, _ lease: Lease, _ opID: UUID, _ maxBytes: Int
    ) async throws -> (read: IOSCoordinatedRead, url: URL) {
        try Task.checkCancellation(); let ctx = try await admit(loc, lease: lease, opID: opID)
        return try await runWithTicket(ctx.ticket) {
            let payload = try await perform(ctx.ticket, ctx.timeout) {
                try await ctx.files.readFile(url: loc.fileURL, relativePath: loc.relativePath,
                                             maximumByteCount: maxBytes, root: ctx.rootURL)
            }
            if payload.data.count > maxBytes { throw WSErr.tooLarge }
            try await MainActor.run { _ = try accept(ctx.ticket); finish(ctx.ticket) }
            return (.init(operationID: opID, location: loc, data: payload.data), payload.coordinatedURL)
        }
    }

    func beginSnapshot(_ grant: WSGrant, _ lease: Lease, _ reqID: UUID) throws -> Adm {
        guard lease.grant.workspaceID == grant.workspaceID, lease.grant.accessGeneration == grant.accessGeneration,
              PathAuth.sameFile(lease.grant.rootURL, grant.rootURL) else { throw WSErr.grantChanged }
        if grant.scope == .directory {
            let rec = try record(for: lease)
            if rec.workspaceID != grant.workspaceID { throw WSErr.outsideGrant }
            if rec.generation != grant.accessGeneration { throw WSErr.grantChanged }
            guard rec.scope == .directory else { throw WSErr.requiresDirectoryGrant }
            return admission(ticket: issueTicket(rec, opID: reqID, reqID: reqID), grant: grant)
        }
        let rel = records[grant.workspaceID]?.displayName ?? "file"
        let safeRel = WorkspaceRelativePath(spelling: rel) == nil ? "file" : rel
        let loc = FileLoc.make(grant.workspaceID, gen: grant.accessGeneration, rel: safeRel, url: grant.rootURL)
        return try admit(loc, lease: lease, opID: reqID, reqID: reqID)
    }

    func admission(ticket: Ticket, grant: WSGrant) -> Adm {
        let rec = records[grant.workspaceID], prev = IOSWorkspaceTreeBuilder.previousIDs(from: rec?.latestSnapshot)
        return Adm(ticket: ticket, files: ports.files, timeout: ports.coordinationTimeoutNanoseconds,
                   hidden: includesHiddenEntries, scope: grant.scope, rootURL: grant.rootURL,
                   rootReal: rec.flatMap { try? RootAuth.realPath($0.rootURL) }, name: rec?.displayName ?? "",
                   prevIDs: prev)
    }

    nonisolated func perform<V: Sendable>(
        _ ticket: Ticket, _ timeout: UInt64, _ body: @escaping @Sendable () async throws -> V
    ) async throws -> V {
        try await CoordIO.raceDrained(timeoutNanoseconds: timeout,
                                      onDrain: { _ in await MainActor.run { self.finish(ticket) } }, body: body)
    }

    func boundedMeta(
        url: URL, rel: String, root: URL, onDrain: @escaping @Sendable (Result<FileItem, Error>) async -> Void
    ) async throws -> FileItem {
        let (timeout, files) = (ports.coordinationTimeoutNanoseconds, ports.files)
        return try await CoordIO.raceDrained(timeoutNanoseconds: timeout, onDrain: onDrain, body: {
            try await files.metadata(url: url, relativePath: rel, root: root)
        })
    }

    nonisolated func listTree(_ ctx: Adm) async throws -> [FileItem] {
        var (output, frontier, seen) = ([FileItem](), [""], Set<[UInt8]>([[]]))
        while !frontier.isEmpty {
            try Task.checkCancellation(); let wave = frontier; frontier = []
            let results = try await wave.count == 1
                ? [listOne(wave[0], ctx, ctx.ticket)] : try await listWaveParallel(wave, ctx, maxWorkers: 6)
            for children in results {
                for child in children where seen.insert(Array(child.relativePath.utf8)).inserted {
                    if child.isDirectory,
                       IOSWorkspaceScanPruning.skipsDirectory(child.relativePath, includesHiddenEntries: ctx.hidden)
                    { continue }
                    output.append(child); if child.isDirectory, !child.isSymlink { frontier.append(child.relativePath) }
                }
            }
        }
        return output
    }

    private nonisolated func listOne(_ parent: String, _ ctx: Adm, _ ticket: Ticket) async throws -> [FileItem] {
        if !parent.isEmpty, WorkspaceRelativePath(spelling: parent) == nil { throw WSErr.invalidPath }
        let dirURL = parent.isEmpty ? ctx.rootURL : PathAuth.childURL(root: ctx.rootURL, relative: parent)
        return try await perform(ticket, ctx.timeout) {
            try await ctx.files.list(url: dirURL, relativePath: parent,
                                     root: ctx.rootURL, resolvedRootPath: ctx.rootReal)
        }
    }

    private nonisolated func listWaveParallel(
        _ wave: [String], _ ctx: Adm, maxWorkers: Int
    ) async throws -> [[FileItem]] {
        try await withThrowingTaskGroup(of: (Int, [FileItem]).self) { group in
            var results = Array(repeating: [FileItem](), count: wave.count), nextIdx = 0
            func schedule() {
                guard nextIdx < wave.count else { return }
                let (idx, parent) = (nextIdx, wave[nextIdx]); nextIdx += 1
                group.addTask {
                    guard let tok = await MainActor.run(body: { self.retainOperation(workspaceID: ctx.ticket.wid) })
                    else { throw WSErr.grantChanged }
                    return try await self.runWithTicket(tok) {
                        let children = try await self.listOne(parent, ctx, tok)
                        await MainActor.run { self.finish(tok) }; return (idx, children)
                    }
                }
            }
            for _ in 0 ..< min(maxWorkers, wave.count) {
                schedule()
            }
            while let (idx, children) = try await group.next() {
                results[idx] = children; schedule()
            }
            return results
        }
    }
}
