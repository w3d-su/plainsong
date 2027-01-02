import Foundation
import MarkdownCore

// MARK: - Close & Retirement

extension IOSUIDocumentStore {
    public func close(_ identity: IOSDocumentIdentity) async throws -> IOSDocumentCloseOutcome {
        let entry = try requireEntry(identity)
        if let retirement = entry.retirementTask { return try await retirement.value }
        if let closing = entry.closeTask { return try await closing.value }
        entry.cloudResolution?.cancel()
        entry.phase = .closing
        entry.autosaveTask?.cancel()
        refreshWritableState(entry)
        let task = Task { @MainActor in try await self.performClose(entry) }
        entry.closeTask = task
        defer { entry.closeTask = nil }
        return try await task.value
    }

    /// A scene may leave an unavailable file after its latest edits are durable
    /// and the provider has actually relinquished its writer. An identity the store
    /// does not hold returns without an error: closed history is bounded, so an
    /// evicted identity cannot be told apart from one this store never issued.
    public func retireRetainedWriter(_ identity: IOSDocumentIdentity, disconnecting: Bool) async throws {
        // Evicted terminal IDs have already relinquished their writer.
        guard let registered = byIdentity[identity], !registered.closed else { return }
        let entry = try requireEntry(identity)
        guard disconnecting || entry.fenced || !entry.allowsProviderWrite
            || !leaseStillAuthorizes(entry, generation: entry.accessGeneration),
            disconnecting || entry.explicitReloadOperationID == nil
        else { throw IOSDocumentFailure.closeFailed }
        try await retireForReplacement(entry)
    }

    /// A replacement keeps the old registry slot until every old operation is drained.
    func retireForReplacement(_ entry: IOSDocumentEntry) async throws {
        if let retirement = entry.retirementTask {
            _ = try await retirement.value
            return
        }
        entry.cloudResolution?.cancel()
        entry.conflictTask?.cancel()
        entry.conflictTask = nil
        entry.phase = .retiring
        entry.autosaveTask?.cancel()
        entry.externalToken = nil
        entry.pendingProposal = nil
        entry.explicitReloadOperationID = nil
        refreshWritableState(entry)
        let task = Task { @MainActor in try await self.performRetirement(entry) }
        entry.retirementTask = task
        defer {
            entry.retirementTask = nil
            if case .retiring = entry.phase { entry.phase = .active }
            refreshWritableState(entry)
        }
        _ = try await task.value
    }

    private func performClose(_ entry: IOSDocumentEntry) async throws -> IOSDocumentCloseOutcome {
        defer { finishCloseDefer(entry) }
        let generation = entry.accessGeneration
        await entry.conflictTask?.value
        if entry.session?.isDirty == true, !writeBarrier(entry, allowsClosing: true), entry.allowsProviderWrite {
            _ = try? await saveSnapshot(entry, allowsClosing: true)
        }
        await entry.queue.drain()
        if !entry.fenced || entry.pendingProposal != nil { await drainExternalReadsForClose(entry) }
        if closeMustRetain(entry, generation: generation) { return await retainDraft(entry) }
        guard let session = entry.session else { throw IOSDocumentFailure.unavailable }
        let version = session.version
        do {
            try await entry.filePort.close()
            entry.portClosed = true
            if entry.isUntouchedOpeningSnapshot { entry.externalReadTasks.values.forEach { $0.cancel() } }
        } catch {
            emit(.failed(entry.identity, operationID: UUID(), reason: .closeFailed))
            throw IOSDocumentFailure.closeFailed
        }
        if session.version != version || closeMustRetain(entry, generation: generation) {
            let retained = await retainDraft(entry)
            await reopenRetainedDraft(entry, generation: generation)
            return retained
        }
        entry.externalToken = nil
        entry.pendingProposal = nil
        entry.explicitReloadOperationID = nil
        entry.hasDeferredExternalChange = false
        publishClosed(entry, superseded: false)
        return .closed
    }

    private func finishCloseDefer(_ entry: IOSDocumentEntry) {
        if case .closing = entry.phase { entry.phase = .active }
        guard !entry.closed else { return }
        if entry.hasDeferredExternalChange { startExternalRead(entry) }
        refreshWritableState(entry)
        // A retained conflict can still own an explicit Reload. Resume that
        // request after closing, but never revive an automatic proposal over
        // a later provider fence. Live admission also rejects changed source.
        if let proposal = entry.pendingProposal,
           !entry.fenced || entry.explicitReloadOperationID == proposal.operationID,
           reloadAdmission(for: proposal) == .installable
        {
            emit(.externalReloadRequested(proposal))
        }
        resumeAutosaveAfterClose(entry)
    }

    private func closeMustRetain(_ entry: IOSDocumentEntry, generation: UInt64) -> Bool {
        let externalBlocked = !entry.isUntouchedOpeningSnapshot
            && (entry.hasDeferredExternalChange || entry.externalToken != nil)
        return entry.needsCloseRecovery || externalBlocked || !guardCurrentAuthority(entry, generation: generation)
    }

    func drainExternalReadsForClose(_ entry: IOSDocumentEntry) async {
        while true {
            let reads = Array(entry.externalReadTasks.values)
            if !reads.isEmpty {
                for read in reads {
                    await read.value
                }
                continue
            }
            // A deferred self-notice can be verified after the writer drains. Do not
            // replace an unresolved read, proposal or conflict merely to finish close.
            guard entry.hasDeferredExternalChange, entry.externalToken == nil,
                  entry.pendingProposal == nil, !entry.fenced
            else { return }
            startExternalRead(entry, allowsClosingObservation: true)
            // Revocation or a closed provider keeps the deferred barrier intact.
            guard !entry.externalReadTasks.isEmpty else { return }
        }
    }

    private func retainDraft(_ entry: IOSDocumentEntry) async -> IOSDocumentCloseOutcome {
        do {
            let receipt = try await persistStableRecovery(entry, reason: .closeIncomplete)
            return .retained(recovery: receipt ?? entry.recoveryReceipt)
        } catch {
            publishRecoveryFailure(entry, operationID: UUID())
            return .retained(recovery: entry.recoveryReceipt)
        }
    }

    private func reopenRetainedDraft(_ entry: IOSDocumentEntry, generation: UInt64) async {
        guard entry.portClosed, guardCurrentAuthority(entry, generation: generation) else { return }
        do {
            let opened = try await entry.filePort.open()
            entry.portClosed = false
            guard guardCurrentAuthority(entry, generation: generation) else {
                fenceUnavailable(entry, .documentChanged)
                return
            }
            // Decoding gives up the main actor. A permission notice that arrives meanwhile is
            // newer than what `open` reported, and access can end as well.
            entry.allowsProviderWrite = opened.canWrite
            guard let diskText = await Self.decodeText(opened.data) else {
                throw IOSDocumentFailure.access(.unsupportedType)
            }
            guard guardCurrentAuthority(entry, generation: generation) else {
                fenceUnavailable(entry, .documentChanged)
                return
            }
            guard let baseline = entry.lastPersistedText, ExactSourceText.matches(baseline, diskText) else {
                await beginConflict(entry, reason: .externalConflict, allowRetry: true)
                return
            }
        } catch {
            fenceUnavailable(entry, (mapped(error) as? IOSDocumentFailure) ?? .unavailable)
        }
    }

    private func performRetirement(_ entry: IOSDocumentEntry) async throws -> IOSDocumentCloseOutcome {
        do {
            if !entry.openFinished { _ = try await entry.awaitReady() }
            var retained = try await persistRetirementDraft(entry, existing: nil)
            await entry.queue.drain()
            let reads = Array(entry.externalReadTasks.values)
            reads.forEach { $0.cancel() }
            for read in reads {
                await read.value
            }
            retained = try await persistRetirementDraft(entry, existing: retained)
            if !entry.portClosed {
                try await entry.filePort.close()
                entry.portClosed = true
            }
            retained = try await persistRetirementDraft(entry, existing: retained)
            if let session = entry.session, entry.needsCloseRecovery, retained?.revision.version != session.version {
                throw IOSDocumentFailure.sourceChanged
            }
            publishClosed(entry, superseded: true)
            return retained.map { .retained(recovery: $0) } ?? .closed
        } catch {
            entry.fenced = true
            let failure = (mapped(error) as? IOSDocumentFailure) ?? .closeFailed
            setState(.unavailable(accessGeneration: entry.accessGeneration, reason: failure), entry: entry)
            emit(.failed(entry.identity, operationID: UUID(), reason: failure))
            throw failure
        }
    }

    private func persistRetirementDraft(
        _ entry: IOSDocumentEntry, existing: IOSRecoveryReceipt?
    ) async throws -> IOSRecoveryReceipt? {
        guard entry.needsCloseRecovery else { return existing }
        return try await persistStableRecovery(entry, reason: .closeIncomplete) ?? existing
    }

    public func flushForBackground() async -> [IOSDocumentFlushOutcome] {
        let identities = byIdentity.keys.sorted { $0.rawValue.uuidString < $1.rawValue.uuidString }
        // Flush every document at once. Each one writes its local recovery record before it
        // starts the provider save, so a slow save of one document cannot use up the
        // background time before a later dirty document has its recovery record.
        return await withTaskGroup(of: (Int, IOSDocumentFlushOutcome?).self) { group in
            for (idx, identity) in identities.enumerated() {
                group.addTask { await (idx, self.flushIfOpen(identity)) }
            }
            var outcomes: [(Int, IOSDocumentFlushOutcome)] = []
            for await (idx, outcome) in group {
                if let outcome { outcomes.append((idx, outcome)) }
            }
            return outcomes.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private func flushIfOpen(_ identity: IOSDocumentIdentity) async -> IOSDocumentFlushOutcome? {
        guard let entry = byIdentity[identity], !entry.closed, !entry.superseded else { return nil }
        return await flush(entry)
    }

    func flush(_ entry: IOSDocumentEntry) async -> IOSDocumentFlushOutcome? {
        guard let session = entry.session, session.isDirty || entry.inFlightText != nil else { return nil }
        let receipt = try? await persistRecovery(entry, reason: .backgroundDeadline)
        let fallback: IOSDocumentFlushOutcome = receipt.map { .recovered($0) }
            ?? .retained(entry.identity, .recoveryFailed)
        if Task.isCancelled { return fallback }
        let gate = FlushGate(fallback: fallback)
        let saveTask = Task { @MainActor in await gate.resolve(self.finishFlushSave(entry, receipt: receipt)) }
        let timeout = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: self.timing.backgroundFlushNanoseconds) } catch { return }
            await gate.resolve(fallback)
        }
        let outcome = await gate.result()
        timeout.cancel()
        saveTask.cancel()
        return outcome
    }

    private func finishFlushSave(
        _ entry: IOSDocumentEntry, receipt: IOSRecoveryReceipt?
    ) async -> IOSDocumentFlushOutcome {
        if entry.fenced || !entry.allowsProviderWrite {
            return receipt.map { .recovered($0) } ?? .retained(entry.identity, .conflict)
        }
        do { return try await .saved(save(entry.identity)) } catch {
            return receipt.map { .recovered($0) }
                ?? .retained(entry.identity, (mapped(error) as? IOSDocumentFailure) ?? .indeterminate)
        }
    }

    func emit(_ event: IOSDocumentEvent) {
        for handler in observations.compactMap(\.1.handler) {
            handler(event)
        }
    }

    func mapped(_ error: Error) -> Error {
        if error is CancellationError || error is IOSDocumentFailure { return error }
        return (error as? IOSWorkspaceFailure).map(IOSDocumentFailure.access) ?? IOSDocumentFailure.unavailable
    }

    func requireEntry(_ identity: IOSDocumentIdentity) throws -> IOSDocumentEntry {
        guard let entry = byIdentity[identity], !entry.closed, !entry.superseded, entry.session != nil else {
            throw IOSDocumentFailure.unavailable
        }
        return entry
    }

    func publishClosed(_ entry: IOSDocumentEntry, superseded: Bool) {
        entry.checkpoint = nil
        entry.durableCheckpointIDs.removeAll()
        entry.retainedDraft = nil
        entry.phase = .closed(superseded: superseded)
        entry.fenced = true
        entry.allowsProviderWrite = false
        entry.textTask?.cancel()
        entry.autosaveTask?.cancel()
        entry.conflictTask?.cancel()
        entry.conflictTask = nil
        setState(.closed(accessGeneration: entry.accessGeneration), entry: entry)
        if byResource[entry.resourceKey] === entry { byResource[entry.resourceKey] = nil }
        entry.filePort.setHandler(nil)
        if recentlyClosed.count == Self.closedHistoryLimit { recentlyClosed.removeFirst() }
        recentlyClosed.append((entry.identity, entry.accessGeneration))
        byIdentity[entry.identity] = nil
        entry.lease.release()
        entry.coalescedLeases.forEach { $0.release() }
        entry.coalescedLeases = []
        emit(.closed(entry.identity))
    }
}
