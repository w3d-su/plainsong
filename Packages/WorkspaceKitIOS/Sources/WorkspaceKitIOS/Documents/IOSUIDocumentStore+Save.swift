import Foundation
import MarkdownCore

private struct RecoveryDraft {
    let record: IOSRecoveryRecord
    let isCheckpoint: Bool
    let cachedReceipt: IOSRecoveryReceipt?
}

extension IOSUIDocumentStore {
    func writeBarrier(_ entry: IOSDocumentEntry, allowsClosing: Bool = false) -> Bool {
        entry.fenced || entry.externalToken != nil || entry.pendingProposal != nil
            || entry.hasDeferredExternalChange
            || entry.isRetiring || entry.portClosed || (entry.isClosing && !allowsClosing)
    }

    func refreshWritableState(_ entry: IOSDocumentEntry) {
        guard !entry.closed, !entry.superseded, !entry.fenced else { return }
        let writable = entry.allowsProviderWrite
            && leaseStillAuthorizes(entry, generation: entry.accessGeneration)
            && !writeBarrier(entry)
        if case let .saving(_, generation, operationID) = entry.state, entry.inFlightText != nil {
            setState(.saving(canWrite: writable, accessGeneration: generation, operationID: operationID), entry: entry)
        } else {
            setState(.ready(canWrite: writable, accessGeneration: entry.accessGeneration), entry: entry)
        }
    }

    public func save(_ identity: IOSDocumentIdentity) async throws -> IOSSaveAcknowledgement {
        try Task.checkCancellation()
        let entry = try requireEntry(identity)
        guard entry.session != nil else { throw IOSDocumentFailure.unavailable }
        guard !writeBarrier(entry) else { throw IOSDocumentFailure.conflict }
        return try await saveSnapshot(entry, allowsClosing: false)
    }

    func saveSnapshot(_ entry: IOSDocumentEntry, allowsClosing: Bool) async throws -> IOSSaveAcknowledgement {
        guard let session = entry.session else { throw IOSDocumentFailure.unavailable }
        let operation = IOSDocumentSaveOperation(
            sequence: entry.nextSequence + 1, operationID: UUID(),
            snapshotText: session.text, capturedVersion: session.version,
            accessGeneration: entry.accessGeneration, identity: entry.identity, allowsClosing: allowsClosing
        )
        entry.nextSequence = operation.sequence
        let acknowledgement = try await enqueue(entry, operation)
        await discardSupersededCheckpoints(entry, newerVersion: operation.capturedVersion, requireClean: true)
        if let record = entry.checkpoint, record.revisionVersion == operation.capturedVersion,
           !entry.fenced, !session.isDirty, session.version == operation.capturedVersion
        {
            do {
                try await recovery.discard(
                    recordID: record.recordID, persistedText: acknowledgement.savedText,
                    liveText: session.text, liveVersion: session.version
                )
                clearCheckpointSlot(record.recordID, entry: entry)
            } catch {}
        }
        return acknowledgement
    }

    func discardSupersededCheckpoints(_ entry: IOSDocumentEntry, newerVersion: Int, requireClean: Bool) async {
        if requireClean {
            guard !entry.fenced, let session = entry.session, !session.isDirty, session.version == newerVersion else {
                return
            }
        }
        let staleIDs = entry.durableCheckpointIDs.compactMap { id, ver in ver < newerVersion ? id : nil }
        for recordID in staleIDs {
            do {
                try await recovery.discardSuperseded(
                    recordID: recordID, documentID: entry.identity.rawValue, newerVersion: newerVersion
                )
            } catch { continue }
            clearCheckpointSlot(recordID, entry: entry)
        }
    }

    private func clearCheckpointSlot(_ recordID: UUID, entry: IOSDocumentEntry) {
        entry.durableCheckpointIDs[recordID] = nil
        if entry.checkpoint?.recordID == recordID { entry.checkpoint = nil }
        if entry.recoveryReceipt?.recordID == recordID { entry.recoveryReceipt = nil }
    }

    func watchEdits(_ entry: IOSDocumentEntry) {
        guard let session = entry.session else { return }
        let changes = session.textChanges(includeCurrent: false)
        entry.textTask = Task { @MainActor [weak self, weak entry] in
            for await _ in changes {
                guard let self, let entry else { return }
                scheduleAutosave(entry)
            }
        }
    }

    func resumeAutosaveAfterClose(_ entry: IOSDocumentEntry) {
        guard guardCurrentAuthority(entry, generation: entry.accessGeneration),
              !writeBarrier(entry), entry.allowsProviderWrite, entry.session?.isDirty == true
        else { return }
        scheduleAutosave(entry)
    }

    func scheduleAutosave(_ entry: IOSDocumentEntry) {
        entry.autosaveGeneration += 1
        let generation = entry.autosaveGeneration
        entry.autosaveTask?.cancel()
        entry.autosaveTask = Task { @MainActor [weak self, weak entry] in
            try? await Task.sleep(nanoseconds: self?.timing.autosaveDelayNanoseconds ?? 0)
            guard !Task.isCancelled, let self, let entry, entry.autosaveGeneration == generation,
                  let session = entry.session, session.isDirty,
                  !self.writeBarrier(entry), entry.allowsProviderWrite,
                  guardCurrentAuthority(entry, generation: entry.accessGeneration)
            else { return }
            _ = try? await save(entry.identity)
        }
    }

    private func enqueue(
        _ entry: IOSDocumentEntry, _ operation: IOSDocumentSaveOperation
    ) async throws -> IOSSaveAcknowledgement {
        try await withCheckedThrowingContinuation { continuation in
            entry.queue.enqueue {
                do {
                    try await continuation.resume(returning: self.performSave(entry, operation))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func performSave(
        _ entry: IOSDocumentEntry, _ operation: IOSDocumentSaveOperation
    ) async throws -> IOSSaveAcknowledgement {
        if let failure = saveRefusal(entry, operation) { throw failure }
        if let baseline = entry.lastPersistedText, let session = entry.session, !session.isDirty,
           ExactSourceText.matches(baseline, operation.snapshotText),
           ExactSourceText.matches(session.text, operation.snapshotText)
        {
            entry.lastAcknowledgedSequence = max(entry.lastAcknowledgedSequence, operation.sequence)
            let ack = makeAcknowledgement(entry, operation)
            entry.lastAcknowledgement = ack
            emit(.saveCompleted(ack))
            return ack
        }
        entry.inFlightText = operation.snapshotText
        let writable = !writeBarrier(entry) && entry.allowsProviderWrite
            && leaseStillAuthorizes(entry, generation: entry.accessGeneration)
        setState(.saving(canWrite: writable, accessGeneration: entry.accessGeneration,
                         operationID: operation.operationID), entry: entry)
        if let failure = saveRefusal(entry, operation) {
            entry.inFlightText = nil
            refreshIfLive(entry)
            throw failure
        }
        let disposition: IOSDocumentFileWriteDisposition = await withCheckedContinuation { continuation in
            var resumed = false
            entry.filePort.save(
                snapshot: IOSDocumentTextCodec.encode(operation.snapshotText), operationID: operation.operationID
            ) { disposition in
                self.applySaveResult(entry, operation, disposition)
                if !resumed {
                    resumed = true
                    continuation.resume(returning: disposition)
                }
            }
        }
        switch disposition {
        case .stored:
            guard let ack = entry.lastAcknowledgement, ack.operationID == operation.operationID else {
                throw IOSDocumentFailure.documentChanged
            }
            return ack
        case .failed: throw IOSDocumentFailure.saveFailed
        case .indeterminate: throw IOSDocumentFailure.indeterminate
        }
    }

    private func refreshIfLive(_ entry: IOSDocumentEntry) {
        if entry.openFinished, !entry.closed, !entry.superseded, byResource[entry.resourceKey] === entry {
            refreshWritableState(entry)
        }
    }

    private func saveRefusal(_ entry: IOSDocumentEntry, _ op: IOSDocumentSaveOperation) -> IOSDocumentFailure? {
        guard entry.identity == op.identity, guardCurrentAuthority(entry, generation: op.accessGeneration) else {
            return .documentChanged
        }
        if writeBarrier(entry, allowsClosing: op.allowsClosing) { return .conflict }
        return entry.allowsProviderWrite ? nil : .access(.readOnly)
    }

    private func applySaveResult(
        _ entry: IOSDocumentEntry, _ op: IOSDocumentSaveOperation, _ disposition: IOSDocumentFileWriteDisposition
    ) {
        guard entry.identity == op.identity, guardCurrentAuthority(entry, generation: op.accessGeneration),
              byResource[entry.resourceKey] === entry
        else {
            entry.inFlightText = nil
            refreshIfLive(entry)
            return
        }
        guard op.sequence > entry.lastAcknowledgedSequence else { return }
        switch disposition {
        case .stored:
            guard let session = entry.session else { return }
            session.rebaseSavedText(to: op.snapshotText)
            entry.lastPersistedText = op.snapshotText
            entry.lastAcknowledgedSequence = op.sequence
            entry.inFlightText = nil
            let ack = makeAcknowledgement(entry, op)
            entry.lastAcknowledgement = ack
            refreshWritableState(entry)
            emit(.saveCompleted(ack))
            emitSnapshot(entry)
        case .failed:
            entry.lastAcknowledgedSequence = op.sequence
            entry.inFlightText = nil
            if !entry.fenced { refreshWritableState(entry) }
            emit(.failed(entry.identity, operationID: op.operationID, reason: .saveFailed))
        case .indeterminate:
            entry.lastAcknowledgedSequence = op.sequence
            if !entry.fenced { fenceUnavailable(entry, .indeterminate) }
            entry.session?.invalidateSavedText()
            emitSnapshot(entry)
            entry.inFlightText = nil
            emit(.failed(entry.identity, operationID: op.operationID, reason: .indeterminate))
        }
    }

    private func makeAcknowledgement(
        _ entry: IOSDocumentEntry, _ op: IOSDocumentSaveOperation
    ) -> IOSSaveAcknowledgement {
        IOSSaveAcknowledgement(
            operationID: op.operationID,
            revision: IOSDocumentRevision(documentID: op.identity, version: op.capturedVersion),
            savedText: op.snapshotText, location: entry.location
        )
    }

    func beginConflict(_ entry: IOSDocumentEntry, reason: IOSRecoveryReason, allowRetry: Bool) async {
        guard guardCurrentAuthority(entry, generation: entry.accessGeneration), let session = entry.session else {
            return
        }
        entry.fenced = true
        entry.autosaveTask?.cancel()
        let captured = session.text
        guard let draft = buildRecoveryDraft(entry, reason: reason) else { return }
        do {
            let receipt = try await recovery.persist(draft.record)
            guard guardCurrentAuthority(entry, generation: entry.accessGeneration), !entry.hasUnresolvedVersions else {
                return
            }
            entry.retainedDraft = draft.record
            guard ExactSourceText.matches(session.text, captured) else {
                if allowRetry {
                    await beginConflict(entry, reason: reason, allowRetry: false)
                } else {
                    publishRecoveryFailure(entry, operationID: draft.record.operationID)
                }
                return
            }
            entry.fenced = true
            entry.recoveryReceipt = receipt
            setState(.conflict(accessGeneration: entry.accessGeneration, recovery: receipt), entry: entry)
            emit(.recoveryPersisted(receipt))
        } catch {
            if guardCurrentAuthority(entry, generation: entry.accessGeneration) {
                publishRecoveryFailure(entry, operationID: draft.record.operationID)
            }
        }
    }

    func publishRecoveryFailure(_ entry: IOSDocumentEntry, operationID: UUID) {
        entry.fenced = true
        setState(.unavailable(accessGeneration: entry.accessGeneration, reason: .recoveryFailed), entry: entry)
        emit(.failed(entry.identity, operationID: operationID, reason: .recoveryFailed))
    }

    private func buildRecoveryDraft(_ entry: IOSDocumentEntry, reason: IOSRecoveryReason) -> RecoveryDraft? {
        guard let session = entry.session else { return nil }
        let isCheckpoint = reason == .backgroundDeadline && !entry.fenced
        let existing = isCheckpoint ? entry.checkpoint : entry.retainedDraft
        let baseline = entry.lastPersistedText ?? ""
        if let existing, existing.revisionVersion == session.version,
           ExactSourceText.matches(existing.source, session.text),
           ExactSourceText.matches(existing.baseline, baseline)
        {
            let cached = isCheckpoint && entry.durableCheckpointIDs[existing.recordID] != nil
                && entry.recoveryReceipt?.recordID == existing.recordID ? entry.recoveryReceipt : nil
            return RecoveryDraft(record: existing, isCheckpoint: isCheckpoint, cachedReceipt: cached)
        }
        let record = IOSRecoveryRecord(
            recordID: UUID(), operationID: UUID(), documentID: entry.identity.rawValue,
            revisionVersion: session.version, workspaceID: entry.location.workspaceID.rawValue,
            accessGeneration: entry.accessGeneration, resourceID: entry.location.resourceID?.rawValue,
            relativePathUTF8: Data(entry.location.relativePath.utf8),
            fileURLPath: entry.location.fileURL.path(percentEncoded: false),
            source: session.text, baseline: baseline,
            reason: entry.fenced && reason == .backgroundDeadline ? .closeIncomplete : reason
        )
        return RecoveryDraft(record: record, isCheckpoint: isCheckpoint, cachedReceipt: nil)
    }

    func persistRecovery(_ entry: IOSDocumentEntry, reason: IOSRecoveryReason) async throws -> IOSRecoveryReceipt {
        guard let draft = buildRecoveryDraft(entry, reason: reason) else { throw IOSDocumentFailure.recoveryFailed }
        if let cached = draft.cachedReceipt { return cached }
        let receipt = try await recovery.persist(draft.record)
        if draft.isCheckpoint {
            entry.durableCheckpointIDs[draft.record.recordID] = draft.record.revisionVersion
            let latestVersion = max(entry.checkpoint?.revisionVersion ?? -1, draft.record.revisionVersion)
            if draft.record.revisionVersion >= (entry.checkpoint?.revisionVersion ?? -1) {
                entry.checkpoint = draft.record
            }
            await discardSupersededCheckpoints(entry, newerVersion: latestVersion, requireClean: false)
        } else {
            entry.retainedDraft = draft.record
        }
        entry.recoveryReceipt = receipt
        emit(.recoveryPersisted(receipt))
        return receipt
    }

    func persistStableRecovery(
        _ entry: IOSDocumentEntry, reason: IOSRecoveryReason
    ) async throws -> IOSRecoveryReceipt? {
        guard let session = entry.session else { return nil }
        for _ in 0 ..< 3 {
            guard entry.needsCloseRecovery else { return entry.recoveryReceipt }
            let (version, text) = (session.version, session.text)
            let receipt = try await persistRecovery(entry, reason: reason)
            if session.version == version, ExactSourceText.matches(session.text, text) { return receipt }
        }
        throw IOSDocumentFailure.sourceChanged
    }
}

actor FlushGate {
    private let fallback: IOSDocumentFlushOutcome
    private var continuation: CheckedContinuation<IOSDocumentFlushOutcome, Never>?
    private var value: IOSDocumentFlushOutcome?
    init(fallback: IOSDocumentFlushOutcome) {
        self.fallback = fallback
    }

    func resolve(_ outcome: IOSDocumentFlushOutcome) {
        guard value == nil else { return }
        value = outcome
        continuation?.resume(returning: outcome)
        continuation = nil
    }

    func result() async -> IOSDocumentFlushOutcome {
        if let value { return value }
        if Task.isCancelled {
            resolve(fallback)
            return value ?? fallback
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let value {
                    continuation.resume(returning: value)
                } else if Task.isCancelled {
                    self.value = fallback
                    continuation.resume(returning: fallback)
                } else {
                    self.continuation = continuation
                }
            }
        } onCancel: { Task { await self.resolve(self.fallback) } }
    }
}
