import Foundation
import MarkdownCore
import WorkspaceCore

private struct ReadPayload {
    let token: UUID, ver: Int, gen: UInt64, id: DocID, text: String, stats: TextStatistics, url: URL
}

extension IOSUIDocumentStore {
    func writeBarrier(_ entry: DocEntry, allowsClosing: Bool = false) -> Bool {
        entry.fenced || entry.externalToken != nil || entry.pendingProposal != nil || entry.hasDeferredExternalChange
            || entry.isRetiring || entry.portClosed || (entry.isClosing && !allowsClosing)
    }

    func refreshWritableState(_ entry: DocEntry) {
        guard !entry.closed, !entry.superseded, !entry.fenced else { return }
        let ok = entry.allowsProviderWrite && !writeBarrier(entry) && leaseStillAuthorizes(
            entry,
            entry.accessGeneration
        )
        if case let .saving(_, gen, opID) = entry.state, entry.inFlightText != nil {
            setState(.saving(canWrite: ok, accessGeneration: gen, operationID: opID), entry: entry)
        } else { setState(.ready(canWrite: ok, accessGeneration: entry.accessGeneration), entry: entry) }
    }

    public func save(_ identity: IOSDocumentIdentity) async throws -> IOSSaveAcknowledgement {
        try Task.checkCancellation(); let entry = try requireEntry(identity)
        guard entry.session != nil else { throw DocErr.unavailable }
        guard !writeBarrier(entry) else { throw DocErr.conflict }
        return try await saveSnapshot(entry, allowsClosing: false)
    }

    func saveSnapshot(_ entry: DocEntry, allowsClosing: Bool) async throws -> SaveAck {
        guard let ses = entry.session else { throw DocErr.unavailable }
        let op = SaveOp(sequence: entry.nextSequence + 1, operationID: UUID(), snapshotText: ses.text,
                        capturedVersion: ses.version, accessGeneration: entry.accessGeneration,
                        identity: entry.identity, allowsClosing: allowsClosing)
        entry.nextSequence = op.sequence
        let ack = try await entry.queue.run { try await self.performSave(entry, op) }
        await discardSupersededCheckpoints(entry, newerVersion: op.capturedVersion, requireClean: true)
        if let rec = entry.checkpoint, rec.revisionVersion == op.capturedVersion, !entry.fenced, !ses.isDirty,
           ses.version == op.capturedVersion,
           await (try? recovery.discard(recordID: rec.recordID, persistedText: ack.savedText,
                                        liveText: ses.text, liveVersion: ses.version)) != nil
        {
            entry.durableCheckpointIDs[rec.recordID] = nil; entry.checkpoint = nil
            if entry.recoveryReceipt?.recordID == rec.recordID { entry.recoveryReceipt = nil }
        }
        return ack
    }

    func discardSupersededCheckpoints(_ entry: DocEntry, newerVersion: Int, requireClean: Bool) async {
        guard !requireClean
            || (!entry.fenced && entry.session?.isDirty == false && entry.session?.version == newerVersion)
        else { return }
        for recID in entry.durableCheckpointIDs.compactMap({ $0.value < newerVersion ? $0.key : nil }) {
            let ok = await (try? recovery.discardSuperseded(recordID: recID, documentID: entry.identity.rawValue,
                                                            newerVersion: newerVersion)) != nil
            if ok {
                entry.durableCheckpointIDs[recID] = nil
                if entry.checkpoint?.recordID == recID { entry.checkpoint = nil }
                if entry.recoveryReceipt?.recordID == recID { entry.recoveryReceipt = nil }
            }
        }
    }

    func scheduleAutosave(_ entry: DocEntry) {
        entry.autosaveGeneration += 1; let gen = entry.autosaveGeneration; entry.autosaveTask?.cancel()
        entry.autosaveTask = Task { @MainActor [weak self, weak entry] in
            try? await Task.sleep(nanoseconds: self?.timing.autosaveDelayNanoseconds ?? 0)
            guard !Task.isCancelled, let self, let entry, entry.autosaveGeneration == gen, let ses = entry.session,
                  ses.isDirty, !self.writeBarrier(entry), entry.allowsProviderWrite,
                  hasAuthority(entry, entry.accessGeneration) else { return }
            _ = try? await save(entry.identity)
        }
    }

    private func makeAck(_ entry: DocEntry, _ op: SaveOp) -> SaveAck {
        .init(operationID: op.operationID, revision: .init(documentID: op.identity, version: op.capturedVersion),
              savedText: op.snapshotText, location: entry.location)
    }

    private func performSave(_ entry: DocEntry, _ op: SaveOp) async throws -> SaveAck {
        if let fail = saveRefusal(entry, op) { throw fail }
        if let base = entry.lastPersistedText, let ses = entry.session, !ses.isDirty,
           ExactText.matches(base, op.snapshotText), ExactText.matches(ses.text, op.snapshotText)
        {
            entry.lastAcknowledgedSequence = max(entry.lastAcknowledgedSequence, op.sequence)
            let ack = makeAck(entry, op); entry.lastAcknowledgement = ack; emit(.saveCompleted(ack)); return ack
        }
        entry.inFlightText = op.snapshotText
        let ok = entry.allowsProviderWrite && !writeBarrier(entry) && leaseStillAuthorizes(
            entry,
            entry.accessGeneration
        )
        setState(.saving(canWrite: ok, accessGeneration: entry.accessGeneration, operationID: op.operationID),
                 entry: entry)
        if let fail = saveRefusal(entry, op) {
            entry.inFlightText = nil
            if entry.openFinished, byResource[entry.resourceKey] === entry { refreshWritableState(entry) }
            throw fail
        }
        let data = IOSDocumentTextCodec.encode(op.snapshotText)
        let disp: IOSDocumentFileWriteDisposition = await withCheckedContinuation { cont in
            var done = false
            entry.filePort.save(snapshot: data, operationID: op.operationID) { disp in
                self.applySaveResult(entry, op, disp); if !done { done = true; cont.resume(returning: disp) }
            }
        }
        guard disp == .stored else { throw disp == .failed ? DocErr.saveFailed : .indeterminate }
        guard let ack = entry.lastAcknowledgement,
              ack.operationID == op.operationID else { throw DocErr.documentChanged }
        return ack
    }

    private func saveRefusal(_ entry: DocEntry, _ op: SaveOp) -> DocErr? {
        guard entry.identity == op.identity, hasAuthority(entry, op.accessGeneration) else { return .documentChanged }
        return writeBarrier(entry, allowsClosing: op.allowsClosing) ? .conflict :
            (entry.allowsProviderWrite ? nil : .access(.readOnly))
    }

    private func applySaveResult(_ entry: DocEntry, _ op: SaveOp, _ disp: IOSDocumentFileWriteDisposition) {
        guard entry.identity == op.identity, hasAuthority(entry, op.accessGeneration),
              byResource[entry.resourceKey] === entry
        else {
            entry.inFlightText = nil
            if entry.openFinished, byResource[entry.resourceKey] === entry { refreshWritableState(entry) }
            return
        }
        guard op.sequence > entry.lastAcknowledgedSequence else { return }
        entry.lastAcknowledgedSequence = op.sequence
        switch disp {
        case .stored:
            guard let ses = entry.session else { return }
            ses.rebaseSavedText(to: op.snapshotText); entry.lastPersistedText = op.snapshotText; entry
                .inFlightText = nil
            let ack = makeAck(entry, op); entry.lastAcknowledgement = ack
            refreshWritableState(entry); emit(.saveCompleted(ack)); emitSnapshot(entry)
        case .failed:
            entry.inFlightText = nil; if !entry.fenced { refreshWritableState(entry) }
            emit(.failed(entry.identity, operationID: op.operationID, reason: .saveFailed))
        case .indeterminate:
            if !entry.fenced { fenceUnavailable(entry, .indeterminate) }
            entry.session?.invalidateSavedText(); emitSnapshot(entry); entry.inFlightText = nil
            emit(.failed(entry.identity, operationID: op.operationID, reason: .indeterminate))
        }
    }

    func beginConflict(_ entry: DocEntry, reason: IOSRecoveryReason, allowRetry: Bool) async {
        guard hasAuthority(entry, entry.accessGeneration), let ses = entry.session else { return }
        entry.fenced = true; entry.autosaveTask?.cancel(); let captured = ses.text
        guard let draft = buildRecoveryDraft(entry, reason: reason) else { return }
        do {
            let receipt = try await recovery.persist(draft.0)
            guard hasAuthority(entry, entry.accessGeneration), !entry.hasUnresolvedVersions else { return }
            entry.retainedDraft = draft.0
            guard ExactText.matches(ses.text, captured) else {
                if allowRetry {
                    await beginConflict(entry, reason: reason, allowRetry: false)
                } else { failUnavailable(entry, .recoveryFailed, opID: draft.0.operationID) }
                return
            }
            entry.fenced = true; entry.recoveryReceipt = receipt
            setState(.conflict(accessGeneration: entry.accessGeneration, recovery: receipt), entry: entry)
            emit(.recoveryPersisted(receipt))
        } catch {
            if hasAuthority(entry, entry.accessGeneration) { failUnavailable(
                entry,
                .recoveryFailed,
                opID: draft.0.operationID
            ) }
        }
    }

    private func buildRecoveryDraft(_ entry: DocEntry, reason: IOSRecoveryReason) -> (RecoveryRec, RecoveryRcpt?)? {
        guard let ses = entry.session else { return nil }
        let isCP = reason == .backgroundDeadline && !entry.fenced, base = entry.lastPersistedText ?? ""
        if let cur = isCP ? entry.checkpoint : entry.retainedDraft, cur.revisionVersion == ses.version,
           ExactText.matches(cur.source, ses.text), ExactText.matches(cur.baseline, base)
        {
            let hit = isCP && entry.durableCheckpointIDs[cur.recordID] != nil
                && entry.recoveryReceipt?.recordID == cur.recordID ? entry.recoveryReceipt : nil
            return (cur, hit)
        }
        let loc = entry.location
        let why: IOSRecoveryReason = (entry.fenced && reason == .backgroundDeadline) ? .closeIncomplete : reason
        return (.init(recordID: UUID(), operationID: UUID(), documentID: entry.identity.rawValue,
                      revisionVersion: ses.version, workspaceID: loc.workspaceID.rawValue,
                      accessGeneration: entry.accessGeneration, resourceID: loc.resourceID?.rawValue,
                      relativePathUTF8: Data(loc.relativePath.utf8),
                      fileURLPath: loc.fileURL.path(percentEncoded: false),
                      source: ses.text, baseline: base, reason: why), nil)
    }

    func persistRecovery(_ entry: DocEntry, reason: IOSRecoveryReason) async throws -> RecoveryRcpt {
        let isCP = reason == .backgroundDeadline && !entry.fenced
        guard let (rec, cached) = buildRecoveryDraft(entry, reason: reason) else { throw DocErr.recoveryFailed }
        if let cached { return cached }; let receipt = try await recovery.persist(rec)
        if isCP {
            entry.durableCheckpointIDs[rec.recordID] = rec.revisionVersion
            let latest = max(entry.checkpoint?.revisionVersion ?? -1, rec.revisionVersion)
            if rec.revisionVersion >= (entry.checkpoint?.revisionVersion ?? -1) { entry.checkpoint = rec }
            await discardSupersededCheckpoints(entry, newerVersion: latest, requireClean: false)
        } else { entry.retainedDraft = rec }
        entry.recoveryReceipt = receipt; emit(.recoveryPersisted(receipt)); return receipt
    }

    func persistStableRecovery(_ entry: DocEntry, reason: IOSRecoveryReason) async throws -> RecoveryRcpt? {
        guard let ses = entry.session else { return nil }
        for _ in 0 ..< 3 {
            guard entry.needsCloseRecovery else { return entry.recoveryReceipt }
            let (ver, text) = (ses.version, ses.text), receipt = try await persistRecovery(entry, reason: reason)
            if ses.version == ver, ExactText.matches(ses.text, text) { return receipt }
        }
        throw DocErr.sourceChanged
    }

    func handleFileEvent(_ event: IOSDocumentFileEvent, entry: DocEntry) {
        guard !entry.superseded, !entry.closed else { return }
        switch event {
        case .externalChange: handleExternalChangeNotice(entry)
        case let .writePermissionChanged(writable): handleWritePermissionNotice(writable, entry: entry)
        case .deleted: fenceUnavailable(entry, .access(.notFound))
        case .downloading: fenceUnavailable(entry, .access(.downloading))
        case .offline: fenceUnavailable(entry, .access(.offline))
        case .unexpectedRelocation: fenceUnavailable(entry, .documentChanged)
        case .providerStateChanged: break
        case .unresolvedVersions:
            if case let .unavailable(_, reason) = entry.state, reason != .conflict { return }
            entry.hasUnresolvedVersions = true; entry.externalToken = nil; fenceUnavailable(entry, .conflict)
        }
    }

    private func handleExternalChangeNotice(_ entry: DocEntry) {
        guard !entry.hasUnresolvedVersions else { return }
        if entry.session == nil { entry.hasDeferredExternalChange = true; return }
        if entry.isClosing || entry.portClosed {
            entry.hasDeferredExternalChange = true; entry.autosaveTask?.cancel(); refreshWritableState(entry)
        } else { startExternalRead(entry) }
    }

    private func handleWritePermissionNotice(_ writable: Bool, entry: DocEntry) {
        let changed = entry.allowsProviderWrite != writable; entry.allowsProviderWrite = writable
        if entry.session == nil {
            entry.deferredOpeningWritableNotice = writable; if !writable { entry.receivedReadOnlyDuringOpen = true }
        }
        if writable, entry.isUntouchedOpeningSnapshot {
            if entry.externalToken == nil { startExternalRead(entry) }; return
        }
        guard changed, entry.session != nil, !entry.fenced else { return }
        if writable { handleExternalChangeNotice(entry) } else {
            entry.autosaveTask?.cancel(); refreshWritableState(entry)
        }
    }

    func fenceUnavailable(_ entry: DocEntry, _ reason: DocErr, openingReadbackFailed: Bool = false) {
        entry.openingReadbackFailed = openingReadbackFailed
        if reason != .conflict { entry.cloudResolution?.cancel() }
        entry.providerAvailabilityGeneration &+= 1; entry.clearReload()
        entry.fenced = true; entry.allowsProviderWrite = false; entry.autosaveTask?.cancel()
        setState(.unavailable(accessGeneration: entry.accessGeneration, reason: reason), entry: entry)
    }

    func startExternalRead(_ entry: DocEntry, allowsClosingObservation: Bool = false) {
        guard !entry.isRetiring, !entry.portClosed, !entry.hasUnresolvedVersions, entry.session != nil,
              !entry.isClosing || allowsClosingObservation, hasAuthority(entry, entry.accessGeneration) else { return }
        let tok = UUID(); entry.externalToken = tok; entry.hasDeferredExternalChange = false
        entry.clearReload(); entry.autosaveTask?.cancel(); refreshWritableState(entry)
        let ver = entry.session?.version ?? 0, gen = entry.accessGeneration, id = entry.identity
        let loc = entry.location, lease = entry.lease
        entry.externalReadTasks[tok] = Task { @MainActor [weak self, weak entry] in
            defer { entry?.externalReadTasks[tok] = nil }; guard let self else { return }
            do {
                if let live = entry { await live.queue.drain() }
                guard let live = entry, live.externalToken == tok, hasAuthority(live, gen) else { return }
                let read = try await coordinatedAccess.read(loc, lease: lease, operationID: UUID(),
                                                            maximumByteCount: maximumExternalBytes)
                guard let dec = await Self.offMainDecode(read.data, { ($0, TextStatistics(text: $0)) }) else {
                    if let cur = entry { await failExternalRead(cur, tok, DocErr.access(.unsupportedType)) }; return
                }
                if let cur = entry {
                    await completeExternalRead(cur, .init(token: tok, ver: ver, gen: gen, id: id, text: dec.0,
                                                          stats: dec.1, url: read.location.fileURL))
                }
            } catch { if let cur = entry { await failExternalRead(cur, tok, error) } }
        }
    }

    private func completeExternalRead(_ entry: DocEntry, _ pay: ReadPayload) async {
        guard entry.externalToken == pay.token, entry.identity == pay.id, hasAuthority(entry, pay.gen) else { return }
        entry.awaitsOpeningVerification = false
        if entry.isUntouchedOpeningSnapshot {
            entry.openingReadbackFailed = false; entry.fenced = false
            entry.allowsProviderWrite = entry.filePort.canWrite
        }
        func finishObs() {
            guard entry.externalToken == pay.token else { return }
            entry.externalToken = nil; refreshWritableState(entry)
            if entry.session?.isDirty == true, !writeBarrier(entry) { scheduleAutosave(entry) }
        }
        let own = [entry.inFlightText, entry.lastPersistedText]
            .contains { $0.map { ExactText.matches($0, pay.text) } ?? false }
        if own { finishObs(); return }; guard let ses = entry.session else { return }
        if ExactText.matches(pay.text, ses.text), !ses.isDirty { finishObs(); return }
        if ses.version != pay.ver || ses.isDirty || entry.fenced {
            if ses.isDirty || entry.fenced {
                entry.externalToken = nil; await beginConflict(entry, reason: .externalConflict, allowRetry: true)
            } else if entry.isClosing { entry.hasDeferredExternalChange = true } else { startExternalRead(entry) }
            return
        }
        entry.externalToken = nil; publishReloadProposal(entry, pay.text, pay.stats, pay.url)
    }

    private func failExternalRead(_ entry: DocEntry, _ token: UUID, _ error: Error) async {
        guard entry.externalToken == token, hasAuthority(entry, entry.accessGeneration) else { return }
        let failure = docFailure(error)
        if failure == .access(.notFound) { entry.openingReadbackFailed = false } else if
            entry.awaitsOpeningVerification, !entry.fenced, entry.session?.version == 0,
            entry.session?.isDirty == false { entry.openingReadbackFailed = true }
        entry.awaitsOpeningVerification = false; entry.providerAvailabilityGeneration &+= 1; entry.clearReload()
        entry.fenced = true; entry.externalToken = nil; entry.autosaveTask?.cancel()
        if entry.session?.isDirty == true {
            do { _ = try await persistStableRecovery(entry, reason: .externalConflict) } catch {
                failUnavailable(entry, .recoveryFailed); return
            }
        }
        if hasAuthority(entry, entry.accessGeneration) { failUnavailable(entry, failure) }
    }

    func publishReloadProposal(
        _ entry: DocEntry, _ text: String, _ stats: TextStatistics, _ url: URL, explicit: Bool = false
    ) {
        guard let ses = entry.session else { return }
        let rev = IOSDocumentRevision(documentID: entry.identity, version: ses.version)
        let prop = ReloadProp(operationID: UUID(), capturedRevision: rev, accessGeneration: entry.accessGeneration,
                              text: text, fileURL: url, fileKind: FileKind(url: url) ?? ses.fileKind, statistics: stats)
        entry.pendingProposal = prop; entry.explicitReloadOperationID = explicit ? prop.operationID : nil
        refreshWritableState(entry); if !entry.isClosing { emit(.externalReloadRequested(prop)) }
    }

    public func acknowledgeExternalReload(operationID: UUID, outcome: IOSDocumentReloadOutcome) {
        guard let entry = byIdentity.values.first(where: { $0.pendingProposal?.operationID == operationID }),
              let prop = entry.pendingProposal, prop.operationID == operationID,
              let ses = entry.session, hasAuthority(entry, prop.accessGeneration) else { return }
        func reject() {
            entry.clearReload(); entry.fenced = true; entry.autosaveTask?.cancel()
            setState(.unavailable(accessGeneration: entry.accessGeneration, reason: .sourceChanged), entry: entry)
        }
        switch outcome {
        case let .installed(rev):
            guard rev.documentID == entry.identity, !entry.isClosing, !entry.portClosed else { return }
            if rev.version != ses.version { reject(); return }
            guard ExactText.matches(ses.text, prop.text) else { return }
            ses.rebaseSavedText(to: prop.text); entry.lastPersistedText = prop.text
            entry.clearReload(); entry.openingReadbackFailed = false
            entry.allowsProviderWrite = entry.filePort.canWrite; entry.fenced = false
            refreshWritableState(entry); emitSnapshot(entry)
        case .deferred: break
        case .refused:
            reject(); guard ses.isDirty else { return }; entry.conflictTask?.cancel()
            entry.conflictTask = Task { @MainActor [weak self, weak entry] in
                guard let self, let entry else { return }
                await beginConflict(entry, reason: .externalConflict, allowRetry: true); entry.conflictTask = nil
            }
        }
    }
}
