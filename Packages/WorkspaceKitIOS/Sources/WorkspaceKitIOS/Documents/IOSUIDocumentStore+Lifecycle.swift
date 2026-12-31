import Foundation
import MarkdownCore

public struct IOSCloudVersionReview: Identifiable, Sendable {
    public let id = UUID(); public let revision: IOSDocumentRevision; public let choices: [IOSCloudVersionChoice]
}

public struct IOSCloudVersionChoice: Identifiable, Sendable {
    public let id = UUID(); public let isCurrent: Bool; public let device: String?; public let date: Date?
    public let source: String; let key: IOSCloudVersionKey
}

struct IOSCloudVersionKey: Hashable, @unchecked Sendable { let identifier: AnyHashable, isCurrent: Bool }

struct IOSCloudFileVersion {
    let key: IOSCloudVersionKey; let url: URL; var needsDownload = false
    let device: String?; let date: Date?; let install: (URL) throws -> Void; let resolve: () -> Void

    static func versions(at url: URL) throws -> [Self] {
        guard let cur = NSFileVersion.currentVersionOfItem(at: url) else { throw DocErr.unavailable }
        let all = [cur] + (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [])
        return try all.enumerated().map { idx, ver in
            guard let id = ver.persistentIdentifier as? AnyHashable else { throw DocErr.unavailable }
            let isCur = idx == 0
            return Self(key: .init(identifier: id, isCurrent: isCur), url: isCur ? url : ver.url,
                        needsDownload: !isCur && !ver.hasLocalContents, device: ver.localizedNameOfSavingComputer,
                        date: ver.modificationDate, install: { _ = try ver.replaceItem(at: $0, options: []) },
                        resolve: { ver.isResolved = true; try? ver.remove() })
        }
    }
}

enum IOSCloudVersionIO {
    static func choices(from versions: [CloudVer], limit: Int) throws -> [IOSCloudVersionChoice] {
        try versions.map { ver in
            guard !ver.needsDownload else { throw DocErr.access(.downloading) }
            let data = try IOSDurableFile.readBounded(ver.url, limit: limit)
            guard data.count <= limit else { throw DocErr.access(.tooLarge) }
            guard let src = IOSDocumentTextCodec.decode(data) else { throw DocErr.access(.unsupportedType) }
            return .init(isCurrent: ver.key.isCurrent, device: ver.device, date: ver.date, source: src, key: ver.key)
        }
    }

    static func apply(
        _ selected: UUID, review: IOSCloudVersionReview, at original: URL, versions: [CloudVer],
        limit: Int, cancellation: Progress = Progress(totalUnitCount: 1)
    ) throws {
        let fresh = try choices(from: versions, limit: limit), reviewed = Dictionary(
            grouping: review.choices,
            by: \.key
        )
        guard let chosen = review.choices.first(where: { $0.id == selected }),
              let ver = versions.first(where: { $0.key == chosen.key }),
              Set(fresh.map(\.key)).count == fresh.count, reviewed.count == fresh.count,
              fresh.allSatisfy({ item in
                  guard let hits = reviewed[item.key], hits.count == 1, let exp = hits.first else { return false }
                  return ExactText.matches(item.source, exp.source)
              }), !cancellation.isCancelled else { throw DocErr.documentChanged }
        if !chosen.isCurrent { try ver.install(original) }
        let verified = try IOSDurableFile.readBounded(original, limit: limit)
        guard verified.count <= limit, verified.elementsEqual(chosen.source.utf8) else { throw DocErr.indeterminate }
        versions.filter { !$0.key.isCurrent }.forEach { $0.resolve() }
    }
}

extension IOSUIDocumentStore {
    public func close(_ identity: IOSDocumentIdentity) async throws -> IOSDocumentCloseOutcome {
        let entry = try requireEntry(identity)
        if let retirement = entry.retirementTask { return try await retirement.value }
        if let closing = entry.closeTask { return try await closing.value }
        entry.cloudResolution?.cancel(); entry.closing = true; entry.autosaveTask?.cancel(); refreshWritableState(entry)
        let task = Task { @MainActor in try await self.performClose(entry) }
        entry.closeTask = task; defer { entry.closeTask = nil }; return try await task.value
    }

    public func retireRetainedWriter(_ identity: IOSDocumentIdentity, disconnecting: Bool) async throws {
        guard let registered = byIdentity[identity], !registered.closed else { return }
        let entry = try requireEntry(identity)
        let blocked = entry.fenced || !entry.allowsProviderWrite || !leaseStillAuthorizes(entry, entry.accessGeneration)
        guard disconnecting || (blocked && entry.explicitReloadOperationID == nil) else { throw DocErr.closeFailed }
        try await retireForReplacement(entry)
    }

    func retireForReplacement(_ entry: DocEntry) async throws {
        if let retirement = entry.retirementTask { _ = try await retirement.value; return }
        entry.cloudResolution?.cancel(); entry.conflictTask?.cancel(); entry.conflictTask = nil
        entry.isRetiring = true; entry.autosaveTask?.cancel(); entry.externalToken = nil
        entry.clearReload(); refreshWritableState(entry)
        let task = Task { @MainActor in try await self.performRetirement(entry) }; entry.retirementTask = task
        defer { entry.retirementTask = nil; entry.isRetiring = false; refreshWritableState(entry) }
        _ = try await task.value
    }

    private func performClose(_ entry: DocEntry) async throws -> CloseOut {
        defer { finishCloseDefer(entry) }; let gen = entry.accessGeneration
        func mustRetain() -> Bool {
            let pendingExt = entry.hasDeferredExternalChange || entry.externalToken != nil
            return entry.needsCloseRecovery || !hasAuthority(entry, gen)
                || (!entry.isUntouchedOpeningSnapshot && pendingExt)
        }
        func retain() async -> CloseOut {
            do {
                let rec = try await persistStableRecovery(entry, reason: .closeIncomplete) ?? entry.recoveryReceipt
                return .retained(recovery: rec)
            } catch { failUnavailable(entry, .recoveryFailed); return .retained(recovery: entry.recoveryReceipt) }
        }
        await entry.conflictTask?.value
        if entry.session?.isDirty == true, !writeBarrier(entry, allowsClosing: true), entry.allowsProviderWrite {
            _ = try? await saveSnapshot(entry, allowsClosing: true)
        }
        await entry.queue.drain()
        if !entry.fenced || entry.pendingProposal != nil { await drainExternalReadsForClose(entry) }
        if mustRetain() { return await retain() }
        guard let ses = entry.session else { throw DocErr.unavailable }; let ver = ses.version
        do {
            try await entry.filePort.close(); entry.portClosed = true
            if entry.isUntouchedOpeningSnapshot { entry.externalReadTasks.values.forEach { $0.cancel() } }
        } catch { emit(.failed(entry.identity, operationID: UUID(), reason: .closeFailed)); throw DocErr.closeFailed }
        if ses.version != ver || mustRetain() {
            let retained = await retain(); await reopenRetainedDraft(entry, gen); return retained
        }
        entry.externalToken = nil; entry.clearReload(); entry.hasDeferredExternalChange = false
        publishClosed(entry, superseded: false); return .closed
    }

    private func finishCloseDefer(_ entry: DocEntry) {
        entry.closing = false; guard !entry.closed else { return }
        if entry.hasDeferredExternalChange { startExternalRead(entry) }; refreshWritableState(entry)
        if let prop = entry.pendingProposal, !entry.fenced || entry.explicitReloadOperationID == prop.operationID,
           reloadAdmission(for: prop) == .installable { emit(.externalReloadRequested(prop)) }
        if hasAuthority(entry, entry.accessGeneration), !writeBarrier(entry),
           entry.allowsProviderWrite, entry.session?.isDirty == true { scheduleAutosave(entry) }
    }

    func drainExternalReadsForClose(_ entry: DocEntry) async {
        while true {
            let reads = Array(entry.externalReadTasks.values)
            if !reads.isEmpty { for read in reads {
                await read.value
            }; continue }
            guard entry.hasDeferredExternalChange, entry.externalToken == nil,
                  entry.pendingProposal == nil, !entry.fenced else { return }
            startExternalRead(entry, allowsClosingObservation: true)
            guard !entry.externalReadTasks.isEmpty else { return }
        }
    }

    private func reopenRetainedDraft(_ entry: DocEntry, _ gen: UInt64) async {
        guard entry.portClosed, hasAuthority(entry, gen) else { return }
        do {
            let opened = try await entry.filePort.open(); entry.portClosed = false
            guard hasAuthority(entry, gen) else { fenceUnavailable(entry, .documentChanged); return }
            guard let diskText = await Self.offMainDecode(opened.data, { $0 })
            else { throw DocErr.access(.unsupportedType) }
            entry.allowsProviderWrite = opened.canWrite
            guard let base = entry.lastPersistedText, ExactText.matches(base, diskText) else {
                await beginConflict(entry, reason: .externalConflict, allowRetry: true); return
            }
        } catch { fenceUnavailable(entry, docFailure(error)) }
    }

    private func performRetirement(_ entry: DocEntry) async throws -> CloseOut {
        do {
            func saveDraft(_ cur: RecoveryRcpt?) async throws -> RecoveryRcpt? {
                entry.needsCloseRecovery ? try await (persistStableRecovery(entry, reason: .closeIncomplete) ?? cur)
                    : cur
            }
            if !entry.openFinished { _ = try await entry.awaitReady() }
            var retained = try await saveDraft(nil); await entry.queue.drain()
            let reads = Array(entry.externalReadTasks.values); reads.forEach { $0.cancel() }
            for read in reads {
                await read.value
            }
            retained = try await saveDraft(retained)
            if !entry.portClosed { try await entry.filePort.close(); entry.portClosed = true }
            retained = try await saveDraft(retained)
            if let ses = entry.session, entry.needsCloseRecovery, retained?.revision.version != ses.version {
                throw DocErr.sourceChanged
            }
            publishClosed(entry, superseded: true); return retained.map { .retained(recovery: $0) } ?? .closed
        } catch { let fail = docFailure(error, fallback: .closeFailed); failUnavailable(entry, fail); throw fail }
    }

    public func flushForBackground() async -> [IOSDocumentFlushOutcome] {
        let ids = byIdentity.keys.sorted { $0.rawValue.uuidString < $1.rawValue.uuidString }
        return await withTaskGroup(of: (Int, FlushOut?).self) { group in
            for (idx, id) in ids.enumerated() {
                group.addTask { await (idx, self.flushEntry(id)) }
            }
            var outs: [(Int, FlushOut)] = []
            for await (idx, out) in group {
                if let out { outs.append((idx, out)) }
            }
            return outs.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private func flushEntry(_ id: DocID) async -> FlushOut? {
        guard let cur = byIdentity[id], !cur.closed, !cur.superseded else { return nil }; return await flush(cur)
    }

    func flush(_ entry: DocEntry) async -> FlushOut? {
        guard let ses = entry.session, ses.isDirty || entry.inFlightText != nil else { return nil }
        let receipt = try? await persistRecovery(entry, reason: .backgroundDeadline)
        let finish: @Sendable (DocErr) -> FlushOut = { receipt.map { .recovered($0) } ?? .retained(entry.identity, $0) }
        let fallback = finish(.recoveryFailed); if Task.isCancelled { return fallback }
        let race = IOSDeadlineRace<FlushOut>()
        let saveTask = Task { @MainActor in
            let out: FlushOut
            if entry.fenced || !entry.allowsProviderWrite { out = finish(.conflict) } else {
                do { out = try await .saved(self.save(entry.identity)) } catch {
                    out = finish(self.docFailure(error, fallback: .indeterminate))
                }
            }
            race.claim(.success(out))
        }
        let timer = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: self.timing.backgroundFlushNanoseconds) } catch { return }
            race.claim(.success(fallback))
        }
        let out =
            await (try? withTaskCancellationHandler { try await withCheckedThrowingContinuation { race.store($0) } }
                onCancel: { race.claim(.success(fallback)) }) ?? fallback
        timer.cancel(); saveTask.cancel(); return out
    }

    public func reviewCloudVersions(for identity: IOSDocumentIdentity) async throws -> IOSCloudVersionReview {
        let entry = try requireEntry(identity), rev = try cloudRevision(entry)
        let (url, limit, enumerate) = (entry.location.fileURL, maximumExternalBytes, cloudVersionsAtURL)
        return try await withCloudHold(entry) { timeout, checked in
            func readChecked<V: Sendable>(_ body: @escaping @Sendable (URL) throws -> V) async throws -> V {
                try await CoordIO.coordinate(url: url, read: [.withoutChanges], timeout: timeout) {
                    try body(checked($0))
                }
            }
            for verURL in try await readChecked({ try enumerate($0).filter(\.needsDownload).map(\.url) }) {
                guard try self.cloudRevision(entry) == rev else { throw DocErr.documentChanged }
                try await CoordIO.coordinate(url: verURL, read: [], timeout: timeout) { _ in () }
            }
            let choices = try await readChecked { try IOSCloudVersionIO.choices(from: enumerate($0), limit: limit) }
            guard try self.cloudRevision(entry) == rev else { throw DocErr.documentChanged }
            return IOSCloudVersionReview(revision: rev, choices: choices)
        }
    }

    public func applyCloudVersion(_ selected: UUID, from review: IOSCloudVersionReview) async throws {
        let entry = try requireEntry(review.revision.documentID)
        try await entry.queue.run {
            guard try self.cloudRevision(entry) == review.revision else { throw DocErr.sourceChanged }
            _ = try await self.persistStableRecovery(entry, reason: .externalConflict)
            guard try self.cloudRevision(entry) == review.revision else { throw DocErr.sourceChanged }
            let cancel = Progress(totalUnitCount: 1)
            entry.cloudResolution = cancel; defer { entry.cloudResolution = nil }
            let (url, limit, enumerate) = (entry.location.fileURL, self.maximumExternalBytes, self.cloudVersionsAtURL)
            try await self.withCloudHold(entry) { timeout, checked in
                try await CoordIO.coordinate(url: url, write: .forMerging, timeout: timeout) { urlIn in
                    let proven = try checked(urlIn)
                    try IOSCloudVersionIO.apply(selected, review: review, at: proven,
                                                versions: enumerate(proven), limit: limit, cancellation: cancel)
                }
            }
            guard try self.cloudRevision(entry) == review.revision else { throw DocErr.documentChanged }
        }
    }

    private func withCloudHold<V>(
        _ entry: DocEntry, _ body: (UInt64, @escaping @Sendable (URL) throws -> URL) async throws -> V
    ) async throws -> V {
        let svc = (entry.lease as? IOSRetainedAccessLease)?.accessService
        let ticket = svc?.retainOperation(workspaceID: entry.location.workspaceID)
        let timeout = svc?.ports.coordinationTimeoutNanoseconds ?? IOSWorkspaceAccessPorts.defaultTimeoutNanoseconds
        let (url, root) = (entry.location.fileURL, entry.lease.grant.rootURL)
        defer { if let ticket { svc?.finish(ticket) } }
        return try await body(timeout) { cand in
            let proven = try RootAuth.proveExisting(cand, root: root)
            guard PathAuth.sameFile(cand, url),
                  try cand.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
            else { throw DocErr.documentChanged }
            return proven
        }
    }

    private func cloudRevision(_ entry: DocEntry) throws -> IOSDocumentRevision {
        guard entry.hasUnresolvedVersions, case .unavailable(_, .conflict) = entry.state, !entry.isClosing,
              !entry.portClosed, let ses = entry.session, hasAuthority(entry, entry.accessGeneration)
        else { throw DocErr.documentChanged }
        return .init(documentID: entry.identity, version: ses.version)
    }

    func emit(_ event: IOSDocumentEvent) {
        observations.emit(event)
    }

    func requireEntry(_ id: DocID) throws -> DocEntry {
        guard let ent = byIdentity[id], !ent.closed, !ent.superseded,
              ent.session != nil else { throw DocErr.unavailable }
        return ent
    }

    func publishClosed(_ entry: DocEntry, superseded: Bool) {
        entry.checkpoint = nil; entry.durableCheckpointIDs.removeAll(); entry.retainedDraft = nil
        entry.closed = true; entry.superseded = superseded; entry.closing = false; entry.isRetiring = false
        entry.fenced = true; entry.allowsProviderWrite = false
        entry.textTask?.cancel(); entry.autosaveTask?.cancel(); entry.conflictTask?.cancel(); entry.conflictTask = nil
        setState(.closed(accessGeneration: entry.accessGeneration), entry: entry)
        if byResource[entry.resourceKey] === entry { byResource[entry.resourceKey] = nil }
        entry.filePort.setHandler(nil)
        if recentlyClosed.count == Self.closedHistoryLimit { recentlyClosed.removeFirst() }
        recentlyClosed.append((entry.identity, entry.accessGeneration)); byIdentity[entry.identity] = nil
        entry.lease.release(); entry.coalescedLeases.forEach { $0.release() }; entry.coalescedLeases = []
        emit(.closed(entry.identity))
    }
}
