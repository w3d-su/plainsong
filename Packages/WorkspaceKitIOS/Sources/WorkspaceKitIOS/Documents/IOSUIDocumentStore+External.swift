import Foundation
import MarkdownCore
import WorkspaceCore

private struct ExternalReadPayload {
    let token: UUID
    let capturedVersion: Int
    let generation: UInt64
    let identity: IOSDocumentIdentity
    let text: String
    let statistics: TextStatistics
    let fileURL: URL
}

extension IOSUIDocumentStore {
    func handleFileEvent(_ event: IOSDocumentFileEvent, entry: IOSDocumentEntry) {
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
            entry.hasUnresolvedVersions = true
            entry.externalToken = nil
            fenceUnavailable(entry, .conflict)
        }
    }

    private func handleExternalChangeNotice(_ entry: IOSDocumentEntry) {
        guard !entry.hasUnresolvedVersions else { return }
        if entry.session == nil {
            entry.hasDeferredExternalChange = true
        } else if entry.isClosing || entry.portClosed {
            entry.hasDeferredExternalChange = true
            entry.autosaveTask?.cancel()
            refreshWritableState(entry)
        } else {
            startExternalRead(entry)
        }
    }

    private func handleWritePermissionNotice(_ writable: Bool, entry: IOSDocumentEntry) {
        let changed = entry.allowsProviderWrite != writable
        entry.allowsProviderWrite = writable
        if entry.session == nil {
            entry.deferredOpeningWritableNotice = writable
            entry.receivedReadOnlyDuringOpen = !writable
        }
        if writable, entry.isUntouchedOpeningSnapshot {
            if entry.externalToken == nil { startExternalRead(entry) }
            return
        }
        guard changed, entry.session != nil, !entry.fenced else { return }
        if writable {
            handleExternalChangeNotice(entry)
        } else {
            entry.autosaveTask?.cancel()
            refreshWritableState(entry)
        }
    }

    func invalidateReloadProposals(_ entry: IOSDocumentEntry) {
        // New unknown/unavailable bytes retire published and still-reading reloads.
        entry.providerAvailabilityGeneration &+= 1
        clearPendingProposal(entry)
    }

    func clearPendingProposal(_ entry: IOSDocumentEntry) {
        entry.pendingProposal = nil
        entry.explicitReloadOperationID = nil
    }

    private func rejectReload(_ entry: IOSDocumentEntry) {
        clearPendingProposal(entry)
        entry.fenced = true
        entry.autosaveTask?.cancel()
        setState(.unavailable(accessGeneration: entry.accessGeneration, reason: .sourceChanged), entry: entry)
    }

    func fenceUnavailable(
        _ entry: IOSDocumentEntry, _ reason: IOSDocumentFailure, openingReadbackFailed: Bool = false
    ) {
        entry.openingReadbackFailed = openingReadbackFailed
        if reason != .conflict { entry.cloudResolution?.cancel() }
        invalidateReloadProposals(entry)
        entry.fenced = true
        entry.allowsProviderWrite = false
        entry.autosaveTask?.cancel()
        setState(.unavailable(accessGeneration: entry.accessGeneration, reason: reason), entry: entry)
    }

    func startExternalRead(_ entry: IOSDocumentEntry, allowsClosingObservation: Bool = false) {
        guard !entry.isRetiring, !entry.portClosed, !entry.hasUnresolvedVersions, entry.session != nil,
              !entry.isClosing || allowsClosingObservation,
              guardCurrentAuthority(entry, generation: entry.accessGeneration)
        else { return }
        let token = UUID()
        entry.externalToken = token
        entry.hasDeferredExternalChange = false
        entry.pendingProposal = nil
        entry.explicitReloadOperationID = nil
        entry.autosaveTask?.cancel()
        refreshWritableState(entry)
        let (capturedVersion, generation, identity, location, lease) = (
            entry.session?.version ?? 0, entry.accessGeneration, entry.identity, entry.location, entry.lease
        )
        let task = Task { @MainActor [weak self, weak entry] in
            defer { entry?.externalReadTasks[token] = nil }
            guard let self else { return }
            do {
                if let live = entry { await live.queue.drain() }
                guard let live = entry, live.externalToken == token,
                      guardCurrentAuthority(live, generation: generation)
                else { return }
                let read = try await coordinatedAccess.read(
                    location, lease: lease, operationID: UUID(), maximumByteCount: maximumExternalBytes
                )
                guard let decoded = await Self.decodeAndMeasure(read.data) else {
                    if let current = entry {
                        await failExternalRead(
                            entry: current, token: token, error: IOSDocumentFailure.access(.unsupportedType)
                        )
                    }
                    return
                }
                if let current = entry {
                    let payload = ExternalReadPayload(
                        token: token, capturedVersion: capturedVersion, generation: generation,
                        identity: identity, text: decoded.text, statistics: decoded.statistics,
                        fileURL: read.location.fileURL
                    )
                    await completeExternalRead(entry: current, payload: payload)
                }
            } catch {
                if let current = entry { await failExternalRead(entry: current, token: token, error: error) }
            }
        }
        entry.externalReadTasks[token] = task
    }

    private func completeExternalRead(entry: IOSDocumentEntry, payload: ExternalReadPayload) async {
        guard entry.externalToken == payload.token, entry.identity == payload.identity,
              guardCurrentAuthority(entry, generation: payload.generation)
        else { return }
        entry.awaitsOpeningVerification = false
        if entry.isUntouchedOpeningSnapshot {
            entry.openingReadbackFailed = false
            entry.fenced = false
            entry.allowsProviderWrite = entry.filePort.canWrite
        }
        if matchesSelfWrite(entry, payload.text) {
            finishExternalObservation(entry, token: payload.token)
            return
        }
        guard let session = entry.session else { return }
        if ExactSourceText.matches(payload.text, session.text), !session.isDirty {
            finishExternalObservation(entry, token: payload.token)
            return
        }
        if session.version != payload.capturedVersion || session.isDirty || entry.fenced {
            if session.isDirty || entry.fenced {
                entry.externalToken = nil
                await beginConflict(entry, reason: .externalConflict, allowRetry: true)
            } else if entry.isClosing {
                entry.hasDeferredExternalChange = true
            } else {
                startExternalRead(entry)
            }
            return
        }
        entry.externalToken = nil
        publishReloadProposal(entry, text: payload.text, statistics: payload.statistics, fileURL: payload.fileURL)
    }

    private func matchesSelfWrite(_ entry: IOSDocumentEntry, _ externalText: String) -> Bool {
        if let inFlight = entry.inFlightText, ExactSourceText.matches(inFlight, externalText) { return true }
        if let persisted = entry.lastPersistedText, ExactSourceText.matches(persisted, externalText) { return true }
        return false
    }

    private func finishExternalObservation(_ entry: IOSDocumentEntry, token: UUID) {
        guard entry.externalToken == token else { return }
        entry.externalToken = nil
        refreshWritableState(entry)
        if entry.session?.isDirty == true, !writeBarrier(entry) { scheduleAutosave(entry) }
    }

    private func failExternalRead(entry: IOSDocumentEntry, token: UUID, error: Error) async {
        guard entry.externalToken == token, guardCurrentAuthority(entry, generation: entry.accessGeneration) else {
            return
        }
        let failure = (mapped(error) as? IOSDocumentFailure) ?? .unavailable
        if failure.provesMissingFile {
            entry.openingReadbackFailed = false
        } else if entry.awaitsOpeningVerification, !entry.fenced,
                  entry.session?.version == 0, entry.session?.isDirty == false
        {
            // The open's own verification failed: like a failed opening readback, the snapshot
            // stays untouched unless the session changed or a provider fence superseded it.
            entry.openingReadbackFailed = true
        }
        entry.awaitsOpeningVerification = false
        invalidateReloadProposals(entry)
        entry.fenced = true
        entry.externalToken = nil
        entry.autosaveTask?.cancel()
        if entry.session?.isDirty == true {
            do {
                _ = try await persistStableRecovery(entry, reason: .externalConflict)
            } catch {
                publishRecoveryFailure(entry, operationID: UUID())
                return
            }
        }
        guard guardCurrentAuthority(entry, generation: entry.accessGeneration) else { return }
        setState(.unavailable(accessGeneration: entry.accessGeneration, reason: failure), entry: entry)
        emit(.failed(entry.identity, operationID: UUID(), reason: failure))
    }

    private func publishReloadProposal(
        _ entry: IOSDocumentEntry, text: String, statistics: TextStatistics,
        fileURL: URL, explicitlyRequested: Bool = false
    ) {
        guard let session = entry.session else { return }
        let proposal = IOSDocumentReloadProposal(
            operationID: UUID(),
            capturedRevision: IOSDocumentRevision(documentID: entry.identity, version: session.version),
            accessGeneration: entry.accessGeneration,
            text: text, fileURL: fileURL,
            fileKind: FileKind(url: fileURL) ?? session.fileKind,
            statistics: statistics
        )
        entry.pendingProposal = proposal
        entry.explicitReloadOperationID = explicitlyRequested ? proposal.operationID : nil
        refreshWritableState(entry)
        // Close drains reads to prove the current buffer safe to retire. A native
        // editor would dirty that buffer before its closing acknowledgement can
        // rebase it. Hold the proposal until close either discards it or fails.
        guard !entry.isClosing else { return }
        emit(.externalReloadRequested(proposal))
    }

    public func acknowledgeExternalReload(operationID: UUID, outcome: IOSDocumentReloadOutcome) {
        guard let entry = byIdentity.values.first(where: { $0.pendingProposal?.operationID == operationID }),
              let proposal = entry.pendingProposal, proposal.operationID == operationID,
              let session = entry.session
        else { return }
        guard guardCurrentAuthority(entry, generation: proposal.accessGeneration) else { return }
        switch outcome {
        case let .installed(revision):
            guard revision.documentID == entry.identity,
                  !entry.isClosing, !entry.isRetiring, !entry.portClosed
            else { return }
            if revision.version != session.version {
                rejectReload(entry)
                return
            }
            guard ExactSourceText.matches(session.text, proposal.text) else { return }
            session.rebaseSavedText(to: proposal.text)
            entry.lastPersistedText = proposal.text
            clearPendingProposal(entry)
            entry.openingReadbackFailed = false
            entry.allowsProviderWrite = entry.filePort.canWrite
            entry.fenced = false
            refreshWritableState(entry)
            emitSnapshot(entry)
        case .deferred: break
        case .refused:
            rejectReload(entry)
            if session.isDirty {
                entry.conflictTask?.cancel()
                entry.conflictTask = Task { @MainActor [weak self, weak entry] in
                    guard let self, let entry else { return }
                    await beginConflict(entry, reason: .externalConflict, allowRetry: true)
                    entry.conflictTask = nil
                }
            }
        }
    }

    public func resolveExternal(_ identity: IOSDocumentIdentity, choice: IOSExternalResolution) async throws {
        switch choice {
        case .reload: try await reloadLatest(identity)
        case let .saveCopy(destination, lease): _ = try await saveCopy(identity, destination: destination, lease: lease)
        }
    }

    public func saveCopy(
        _ identity: IOSDocumentIdentity, destination: IOSFileLocation, lease: any IOSWorkspaceAccessLease
    ) async throws -> IOSSaveAcknowledgement {
        let entry = try requireEntry(identity)
        guard let session = entry.session else { throw IOSDocumentFailure.unavailable }
        try validate(destination, lease: lease)
        let (capturedText, capturedVersion, operationID) = (session.text, session.version, UUID())
        let created: IOSCreatedLeaf
        do {
            created = try await coordinatedAccess.createNewLeaf(
                at: destination, data: IOSDocumentTextCodec.encode(capturedText),
                lease: lease, operationID: operationID
            )
        } catch { throw mapped(error) }
        let acknowledgement = IOSSaveAcknowledgement(
            operationID: operationID,
            revision: IOSDocumentRevision(documentID: identity, version: capturedVersion),
            savedText: capturedText, location: created.location
        )
        emit(.saveCompleted(acknowledgement))
        return acknowledgement
    }

    private func reloadLatest(_ identity: IOSDocumentIdentity) async throws {
        let entry = try requireEntry(identity)
        guard let session = entry.session else { throw IOSDocumentFailure.unavailable }
        guard !entry.hasUnresolvedVersions else { throw IOSDocumentFailure.conflict }
        let (capturedVersion, generation, availabilityGen) = (
            session.version, entry.accessGeneration, entry.providerAvailabilityGeneration
        )
        let read = try await coordinatedAccess.read(
            entry.location, lease: entry.lease, operationID: UUID(), maximumByteCount: maximumExternalBytes
        )
        guard let decoded = await Self.decodeAndMeasure(read.data) else {
            throw IOSDocumentFailure.access(.unsupportedType)
        }
        guard guardCurrentAuthority(entry, generation: generation),
              entry.providerAvailabilityGeneration == availabilityGen
        else { throw IOSDocumentFailure.documentChanged }
        guard session.version == capturedVersion else { throw IOSDocumentFailure.sourceChanged }
        publishReloadProposal(
            entry, text: decoded.text, statistics: decoded.statistics,
            fileURL: read.location.fileURL, explicitlyRequested: true
        )
    }

    private nonisolated static func decodeAndMeasure(
        _ data: Data
    ) async -> (text: String, statistics: TextStatistics)? {
        guard data.count >= offMainDecodeThreshold else {
            guard let text = IOSDocumentTextCodec.decode(data) else { return nil }
            return (text, TextStatistics(text: text))
        }
        return await Task.detached(priority: .userInitiated) {
            guard let text = IOSDocumentTextCodec.decode(data) else { return nil }
            return (text, TextStatistics(text: text))
        }.value
    }
}
