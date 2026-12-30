import Foundation
import MarkdownCore
import WorkspaceCore

/// UIDocument-backed document store. `DocumentSession` owns canonical text; save completions
/// rebase its baseline and never overwrite live source.
@MainActor
public final class IOSUIDocumentStore: IOSDocumentStore, IOSDocumentReloadAdmitting {
    static let closedHistoryLimit = 128, maximumOpeningReadbacks = 3
    nonisolated static let offMainDecodeThreshold = 65536

    let coordinatedAccess: any IOSCoordinatedFileAccess, recovery: any IOSRecoveryPersisting
    public var timing: IOSDocumentTiming
    let filePortFactory: @MainActor (URL) -> any IOSDocumentFilePort
    var byResource: [IOSDocumentResourceKey: DocEntry] = [:], byIdentity: [DocID: DocEntry] = [:]
    var recentlyClosed: [(identity: DocID, generation: UInt64)] = [], grantWatches: [WeakGrantWatch] = []
    let observations = IOSObservationBag<IOSDocumentEvent>()
    let cloudVersionsAtURL: @Sendable (URL) throws -> [CloudVer], maximumExternalBytes = 16 * 1024 * 1024

    public convenience init(
        coordinatedAccess: any IOSCoordinatedFileAccess, recoveryDirectory: URL, timing: IOSDocumentTiming = .production
    ) {
        let store = IOSDocumentRecoveryStore(directory: recoveryDirectory)
        self.init(coordinatedAccess: coordinatedAccess, recovery: store, timing: timing,
                  filePortFactory: { UIDocumentFileAdapter(fileURL: $0) })
    }

    init(
        coordinatedAccess: any IOSCoordinatedFileAccess, recovery: any IOSRecoveryPersisting, timing: IOSDocumentTiming,
        cloudVersionsAtURL: @escaping @Sendable (URL) throws -> [CloudVer] = { try CloudVer.versions(at: $0) },
        filePortFactory: @escaping @MainActor (URL) -> any IOSDocumentFilePort
    ) {
        self.coordinatedAccess = coordinatedAccess; self.recovery = recovery
        self.cloudVersionsAtURL = cloudVersionsAtURL; self.timing = timing; self.filePortFactory = filePortFactory
    }

    isolated deinit { grantWatches.forEach { $0.observation.cancel() } }

    public func open(_ loc: IOSFileLocation, lease: any IOSWorkspaceAccessLease) async throws -> IOSDocumentHandle {
        try await load(loc, lease: lease, creating: nil)
    }

    public func create(
        at loc: IOSFileLocation, initialText: String, lease: any IOSWorkspaceAccessLease
    ) async throws -> IOSDocumentHandle {
        try await load(loc, lease: lease, creating: initialText)
    }

    public func state(for identity: IOSDocumentIdentity) -> IOSDocumentState? {
        byIdentity[identity]?.state
            ?? recentlyClosed.last { $0.identity == identity }.map { .closed(accessGeneration: $0.generation) }
    }

    public func snapshot(for identity: IOSDocumentIdentity) -> IOSStoredDocumentSnapshot? {
        byIdentity[identity].flatMap { entry in
            entry.session.map {
                .init(revision: .init(documentID: entry.identity, version: $0.version),
                      document: $0.snapshot, location: entry.location, state: entry.state)
            }
        }
    }

    public func observe(_ handler: @escaping @MainActor (IOSDocumentEvent) -> Void) -> any IOSObservation {
        observations.observe(handler)
    }

    public func recoveryList() async -> IOSRecoveryList {
        await recovery.list()
    }

    public func loadRecovery(recordID: UUID) async throws -> IOSRecoveryRecord {
        let rec = try await recovery.load(recordID)
        guard rec.recordID == recordID else { throw RecErr.corrupt }; return rec
    }

    public func discardRecovery(
        recordID: UUID, persistedText: String, liveText: String, liveVersion: Int
    ) async throws {
        try await recovery.discard(recordID: recordID, persistedText: persistedText,
                                   liveText: liveText, liveVersion: liveVersion)
    }

    public func reloadAdmission(for prop: IOSDocumentReloadProposal) -> IOSDocumentReloadAdmission {
        guard let entry = byIdentity[prop.capturedRevision.documentID], !entry.closed, !entry.superseded,
              entry.pendingProposal?.operationID == prop.operationID else { return .refused(.documentChanged) }
        guard hasAuthority(entry, prop.accessGeneration) else { return .refused(.accessChanged) }
        guard entry.session?.version == prop.capturedRevision.version else { return .refused(.sourceChanged) }
        return (entry.isClosing || entry.portClosed) ? .held : .installable
    }

    public func resolveExternal(_ identity: IOSDocumentIdentity, choice: IOSExternalResolution) async throws {
        if case let .saveCopy(dest, lease) = choice {
            _ = try await saveCopy(identity, destination: dest, lease: lease); return
        }
        let entry = try requireEntry(identity)
        guard let ses = entry.session else { throw DocErr.unavailable }
        guard !entry.hasUnresolvedVersions else { throw DocErr.conflict }
        let (ver, gen, availGen) = (ses.version, entry.accessGeneration, entry.providerAvailabilityGeneration)
        let read = try await coordinatedAccess.read(entry.location, lease: entry.lease, operationID: UUID(),
                                                    maximumByteCount: maximumExternalBytes)
        guard let dec = await Self.offMainDecode(read.data, { ($0, TextStatistics(text: $0)) }) else {
            throw DocErr.access(.unsupportedType)
        }
        guard hasAuthority(entry, gen), entry.providerAvailabilityGeneration == availGen else {
            throw DocErr.documentChanged
        }
        guard ses.version == ver else { throw DocErr.sourceChanged }
        publishReloadProposal(entry, dec.0, dec.1, read.location.fileURL, explicit: true)
    }

    public func saveCopy(
        _ identity: IOSDocumentIdentity, destination: IOSFileLocation, lease: any IOSWorkspaceAccessLease
    ) async throws -> IOSSaveAcknowledgement {
        let entry = try requireEntry(identity); guard let ses = entry.session else { throw DocErr.unavailable }
        try validate(destination, lease: lease); let (text, ver, opID) = (ses.text, ses.version, UUID())
        let created: IOSCreatedLeaf
        do {
            created = try await coordinatedAccess.createNewLeaf(
                at: destination, data: IOSDocumentTextCodec.encode(text), lease: lease, operationID: opID
            )
        } catch { throw (error is CancellationError) ? error : docFailure(error) }
        let ack = SaveAck(operationID: opID, revision: .init(documentID: identity, version: ver),
                          savedText: text, location: created.location)
        emit(.saveCompleted(ack)); return ack
    }
}

extension IOSUIDocumentStore {
    func validate(_ loc: FileLoc, lease: Lease) throws {
        if lease.isReleased { throw DocErr.access(.grantChanged) }
        guard WorkspaceRelativePath(spelling: loc.relativePath) != nil, FileKind(url: loc.fileURL) != nil,
              FileKind(url: URL(fileURLWithPath: loc.relativePath)) != nil
        else { throw DocErr.access(.unsupportedType) }
        let grant = lease.grant
        guard loc.workspaceID == grant.workspaceID, loc.accessGeneration == grant.accessGeneration,
              loc.fileURL.isFileURL, grant.rootURL.isFileURL else { throw DocErr.access(.outsideGrant) }
        let ok = grant.scope == .singleFile
            ? loc.fileURL.path(percentEncoded: false).utf8.elementsEqual(grant.rootURL.path(percentEncoded: false).utf8)
            : PathAuth.directoryContains(root: grant.rootURL, file: loc.fileURL, relativePath: loc.relativePath)
        guard ok else { throw DocErr.access(.outsideGrant) }
    }

    func load(_ loc: FileLoc, lease: Lease, creating text0: String?) async throws -> DocHandle {
        try Task.checkCancellation(); try validate(loc, lease: lease)
        let key = IOSDocumentResourceKey(location: loc)
        while let cur = byResource[key] {
            try Task.checkCancellation()
            guard loc.accessGeneration >= cur.accessGeneration else { throw DocErr.documentChanged }
            if let closing = cur.closeTask { _ = try await closing.value; cur.closeTask = nil; continue }
            if cur.accessGeneration == loc.accessGeneration, !cur.superseded, !cur.closed, !cur.isRetiring {
                if text0 != nil { throw DocErr.access(.alreadyExists) }
                do {
                    let handle = try await cur.awaitReady(); try Task.checkCancellation()
                    if lease !== cur.lease, !cur.coalescedLeases.contains(where: { $0 === lease }) {
                        if cur.closed { lease.release() } else { cur.coalescedLeases.append(lease) }
                    }
                    return handle
                } catch is IOSDocumentRetryOpenSignal { continue }
            }
            try await retireForReplacement(cur)
        }
        let port = filePortFactory(loc.fileURL), entry = DocEntry(.init(rawValue: UUID()), key, loc, lease, port)
        port.setHandler { [weak self, weak entry] ev in if let self, let entry { handleFileEvent(ev, entry: entry) } }
        byResource[key] = entry; byIdentity[entry.identity] = entry; attachGrantWatch(lease)
        emit(.stateChanged(identity: entry.identity, location: entry.location, state: entry.state))
        return try await openOrCreate(entry, key, text0)
    }

    private func openOrCreate(
        _ entry: DocEntry, _ key: IOSDocumentResourceKey, _ text0: String?
    ) async throws -> DocHandle {
        do {
            let (text, canWrite): (String, Bool)
            if let text0 {
                try await entry.filePort.create(snapshot: IOSDocumentTextCodec.encode(text0))
                (text, canWrite) = (text0, entry.filePort.canWrite)
            } else {
                let opened = try await entry.filePort.open()
                guard let dec = await Self.offMainDecode(opened.data, { $0 })
                else { throw DocErr.access(.unsupportedType) }
                (text, canWrite) = (dec, opened.canWrite)
            }
            if !entry
                .hasUnresolvedVersions { entry.allowsProviderWrite = canWrite && !entry.receivedReadOnlyDuringOpen }
            return try await finishOpeningSession(entry, text)
        } catch {
            if byResource[key] === entry { byResource[key] = nil }
            entry.filePort.setHandler(nil); try? await entry.filePort.close(); entry.allowsProviderWrite = false
            let failure = error is CancellationError ? DocErr.unavailable : docFailure(error)
            failUnavailable(entry, failure); byIdentity[entry.identity] = nil
            let waitErr: Error = error is CancellationError ? IOSDocumentRetryOpenSignal() : failure
            entry.resolveOpenWaiters(with: .failure(waitErr)); throw error is CancellationError ? error : failure
        }
    }

    func finishOpeningSession(_ entry: DocEntry, _ initialText: String) async throws -> DocHandle {
        let text = try await runOpeningReadbacks(entry, initialText); try Task.checkCancellation()
        guard hasAuthority(entry, entry.accessGeneration) else { throw DocErr.documentChanged }
        installSession(entry, text, canWrite: entry.allowsProviderWrite && !entry.lease.isReleased)
        if entry.externalToken == nil {
            let untouched = entry.isUntouchedOpeningSnapshot
            if untouched, entry.hasDeferredExternalChange || entry.deferredOpeningWritableNotice {
                startExternalRead(entry)
            } else if !untouched, entry.hasDeferredExternalChange, !entry.fenced {
                entry.awaitsOpeningVerification = true; startExternalRead(entry)
            }
        }
        entry.deferredOpeningWritableNotice = false
        guard let handle = entry.handle() else { throw DocErr.unavailable }
        entry.resolveOpenWaiters(with: .success(handle)); return handle
    }

    private func runOpeningReadbacks(_ entry: DocEntry, _ initialText: String) async throws -> String {
        var text = initialText, count = 0
        while entry.hasDeferredExternalChange, !entry.fenced, count < Self.maximumOpeningReadbacks {
            guard hasAuthority(entry, entry.accessGeneration) else { break }
            try Task.checkCancellation(); count += 1; entry.hasDeferredExternalChange = false
            do {
                let read = try await coordinatedAccess.read(entry.location, lease: entry.lease, operationID: UUID(),
                                                            maximumByteCount: maximumExternalBytes)
                guard !entry.fenced else { break }
                guard let latest = await Self.offMainDecode(read.data, { $0 })
                else { throw DocErr.access(.unsupportedType) }
                text = latest
            } catch {
                if !entry.fenced {
                    let fail = docFailure(error)
                    fenceUnavailable(entry, fail, openingReadbackFailed: fail != .access(.notFound))
                }
            }
        }
        return text
    }

    func installSession(_ entry: DocEntry, _ text: String, canWrite: Bool) {
        let kind = FileKind(url: entry.location.fileURL) ?? .markdown
        let onStats: @MainActor (DocumentSession) -> Void = { [weak self, weak entry] ses in
            guard let self, let entry, byIdentity[entry.identity] === entry,
                  entry.session === ses, !entry.closed else { return }
            emitSnapshot(entry)
        }
        entry.session = DocumentSession(opening: text, url: entry.location.fileURL,
                                        fileKind: kind, onStatisticsReady: onStats)
        entry.lastPersistedText = text
        entry.allowsProviderWrite = canWrite && entry.allowsProviderWrite && !entry.hasUnresolvedVersions
        watchEdits(entry); refreshWritableState(entry); emitSnapshot(entry)
    }

    func watchEdits(_ entry: DocEntry) {
        guard let changes = entry.session?.textChanges(includeCurrent: false) else { return }
        entry.textTask?.cancel()
        entry.textTask = Task { @MainActor [weak self, weak entry] in
            for await _ in changes {
                guard let self, let entry else { return }; scheduleAutosave(entry)
            }
        }
    }

    func failUnavailable(_ entry: DocEntry, _ failure: DocErr, opID: UUID = UUID()) {
        entry.fenced = true
        setState(.unavailable(accessGeneration: entry.accessGeneration, reason: failure), entry: entry)
        emit(.failed(entry.identity, operationID: opID, reason: failure))
    }

    func hasAuthority(_ entry: DocEntry, _ gen: UInt64) -> Bool {
        !entry.superseded && !entry.closed && byResource[entry.resourceKey] === entry
            && entry.accessGeneration == gen && leaseStillAuthorizes(entry, gen)
    }

    func leaseStillAuthorizes(_ entry: DocEntry, _ gen: UInt64) -> Bool {
        let lease = entry.lease
        guard !lease.isReleased, lease.grant.accessGeneration == gen,
              lease.grant.workspaceID == entry.location.workspaceID else { return false }
        return (lease as? IOSRetainedAccessLease)?.authorizesCapturedGeneration() ?? true
    }

    func attachGrantWatch(_ lease: Lease) {
        guard let svc = (lease as? IOSRetainedAccessLease)?.accessService else { return }
        grantWatches.removeAll { if $0.service == nil { $0.observation.cancel(); return true }; return false }
        guard !grantWatches.contains(where: { $0.service === svc }) else { return }
        grantWatches.append(WeakGrantWatch(service: svc, observation: svc.observe { [weak self] event in
            guard case let .invalidated(wid, _) = event, let self else { return }
            for entry in byIdentity.values where entry.location.workspaceID == wid {
                guard entry.openFinished, entry.session != nil else { continue }
                entry.cloudResolution?.cancel(); self.refreshWritableState(entry)
            }
        }))
    }

    func docFailure(_ error: Error, fallback: DocErr = .unavailable) -> DocErr {
        (error as? DocErr) ?? (error as? WSErr).map(DocErr.access) ?? fallback
    }

    func setState(_ state: IOSDocumentState, entry: DocEntry) {
        entry.state = state; emit(.stateChanged(identity: entry.identity, location: entry.location, state: state))
    }

    func emitSnapshot(_ entry: DocEntry) {
        if let snap = snapshot(for: entry.identity) { emit(.snapshotChanged(snap)) }
    }

    nonisolated static func offMainDecode<V: Sendable>(
        _ data: Data, _ map: @escaping @Sendable (String) -> V
    ) async -> V? {
        let decode: @Sendable () -> V? = { IOSDocumentTextCodec.decode(data).map(map) }
        guard data.count >= offMainDecodeThreshold else { return decode() }
        return await Task.detached(priority: .userInitiated, operation: decode).value
    }
}

@MainActor struct WeakGrantWatch { weak var service: IOSWorkspaceAccessService?; let observation: any IOSObservation }
