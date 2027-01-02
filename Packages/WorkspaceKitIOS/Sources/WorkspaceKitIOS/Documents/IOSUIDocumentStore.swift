import Foundation
import MarkdownCore
import WorkspaceCore

/// UIDocument-backed document store. `DocumentSession` owns canonical text; save completions
/// rebase its baseline and never overwrite live source.
@MainActor
public final class IOSUIDocumentStore: IOSDocumentStore, IOSDocumentReloadAdmitting {
    static let closedHistoryLimit = 128
    /// Coordinated reads an open makes for provider change notices before it publishes.
    static let maximumOpeningReadbacks = 3
    nonisolated static let offMainDecodeThreshold = 65536

    let coordinatedAccess: any IOSCoordinatedFileAccess
    let recovery: any IOSRecoveryPersisting
    public var timing: IOSDocumentTiming
    let filePortFactory: @MainActor (URL) -> any IOSDocumentFilePort
    var byResource: [IOSDocumentResourceKey: IOSDocumentEntry] = [:]
    var byIdentity: [IOSDocumentIdentity: IOSDocumentEntry] = [:]
    var recentlyClosed: [(identity: IOSDocumentIdentity, generation: UInt64)] = []
    var observations: [(UUID, IOSObservationHandle<IOSDocumentEvent>)] = []
    var grantWatches: [WeakGrantWatch] = []
    let cloudVersionsAtURL: @Sendable (URL) throws -> [IOSCloudFileVersion]
    let maximumExternalBytes = 16 * 1024 * 1024

    public convenience init(
        coordinatedAccess: any IOSCoordinatedFileAccess,
        recoveryDirectory: URL,
        timing: IOSDocumentTiming = .production
    ) {
        self.init(
            coordinatedAccess: coordinatedAccess,
            recovery: IOSDocumentRecoveryStore(directory: recoveryDirectory),
            timing: timing,
            filePortFactory: { UIDocumentFileAdapter(fileURL: $0) }
        )
    }

    init(
        coordinatedAccess: any IOSCoordinatedFileAccess,
        recovery: any IOSRecoveryPersisting,
        timing: IOSDocumentTiming,
        cloudVersionsAtURL: @escaping @Sendable (URL) throws -> [IOSCloudFileVersion] = {
            try IOSCloudFileVersion.versions(at: $0)
        },
        filePortFactory: @escaping @MainActor (URL) -> any IOSDocumentFilePort
    ) {
        self.coordinatedAccess = coordinatedAccess
        self.recovery = recovery
        self.cloudVersionsAtURL = cloudVersionsAtURL
        self.timing = timing
        self.filePortFactory = filePortFactory
    }

    /// `isolated deinit` needs Swift 6.2, newer than the Xcode 16.4 used in CI.
    deinit {
        let watches = grantWatches
        Task { @MainActor in watches.forEach { $0.observation.cancel() } }
    }

    public func open(
        _ location: IOSFileLocation, lease: any IOSWorkspaceAccessLease
    ) async throws -> IOSDocumentHandle {
        try Task.checkCancellation()
        try validate(location, lease: lease)
        return try await load(location, lease: lease, creating: nil)
    }

    public func create(
        at location: IOSFileLocation, initialText: String, lease: any IOSWorkspaceAccessLease
    ) async throws -> IOSDocumentHandle {
        try Task.checkCancellation()
        try validate(location, lease: lease)
        return try await load(location, lease: lease, creating: initialText)
    }

    public func state(for identity: IOSDocumentIdentity) -> IOSDocumentState? {
        if let entry = byIdentity[identity] { return entry.state }
        return recentlyClosed.last { $0.identity == identity }.map { .closed(accessGeneration: $0.generation) }
    }

    public func snapshot(for identity: IOSDocumentIdentity) -> IOSStoredDocumentSnapshot? {
        byIdentity[identity].flatMap(storedSnapshot)
    }

    public func observe(_ handler: @escaping @MainActor (IOSDocumentEvent) -> Void) -> any IOSObservation {
        let observation = IOSObservationHandle(handler: handler)
        let token = observation.token
        observations.append((token, observation))
        observation.onCancel = { [weak self] in self?.observations.removeAll { $0.0 == token } }
        return observation
    }

    public func recoveryList() async -> IOSRecoveryList {
        await recovery.list()
    }

    /// Reads the same private recovery store used by document persistence.
    /// A record's historical path and grant metadata never authorize document I/O.
    public func loadRecovery(recordID: UUID) async throws -> IOSRecoveryRecord {
        let record = try await recovery.load(recordID)
        guard record.recordID == recordID else { throw IOSRecoveryDiscardError.corrupt }
        return record
    }

    public func discardRecovery(
        recordID: UUID, persistedText: String, liveText: String, liveVersion: Int
    ) async throws {
        try await recovery.discard(
            recordID: recordID, persistedText: persistedText, liveText: liveText, liveVersion: liveVersion
        )
    }

    public func reloadAdmission(for proposal: IOSDocumentReloadProposal) -> IOSDocumentReloadAdmission {
        guard let entry = byIdentity[proposal.capturedRevision.documentID], !entry.closed, !entry.superseded,
              entry.pendingProposal?.operationID == proposal.operationID
        else { return .refused(.documentChanged) }
        guard guardCurrentAuthority(entry, generation: proposal.accessGeneration) else {
            return .refused(.accessChanged)
        }
        guard entry.session?.version == proposal.capturedRevision.version else { return .refused(.sourceChanged) }
        return (entry.isClosing || entry.isRetiring || entry.portClosed) ? .held : .installable
    }
}

extension IOSUIDocumentStore {
    func validate(_ location: IOSFileLocation, lease: any IOSWorkspaceAccessLease) throws {
        if lease.isReleased { throw IOSDocumentFailure.access(.grantChanged) }
        guard WorkspaceRelativePath(spelling: location.relativePath) != nil,
              FileKind(url: location.fileURL) != nil,
              FileKind(url: URL(fileURLWithPath: location.relativePath)) != nil
        else { throw IOSDocumentFailure.access(.unsupportedType) }
        let grant = lease.grant
        guard location.workspaceID == grant.workspaceID,
              location.accessGeneration == grant.accessGeneration,
              location.fileURL.isFileURL, grant.rootURL.isFileURL
        else { throw IOSDocumentFailure.access(.outsideGrant) }
        let authorized = switch grant.scope {
        case .singleFile:
            location.fileURL.path(percentEncoded: false).utf8
                .elementsEqual(grant.rootURL.path(percentEncoded: false).utf8)
        case .directory:
            IOSWorkspacePathAuthority.directoryContains(
                root: grant.rootURL, file: location.fileURL, relativePath: location.relativePath
            )
        }
        guard authorized else { throw IOSDocumentFailure.access(.outsideGrant) }
    }

    func load(
        _ location: IOSFileLocation, lease: any IOSWorkspaceAccessLease, creating initialText: String?
    ) async throws -> IOSDocumentHandle {
        let key = IOSDocumentResourceKey(location: location)
        if let coalesced = try await resolveExistingEntry(
            key: key, location: location, lease: lease, creating: initialText
        ) {
            return coalesced
        }
        let port = filePortFactory(location.fileURL)
        let entry = IOSDocumentEntry(
            identity: IOSDocumentIdentity(rawValue: UUID()), resourceKey: key,
            location: location, lease: lease, filePort: port, allowsProviderWrite: true
        )
        port.setHandler { [weak self, weak entry] event in
            guard let self, let entry else { return }
            handleFileEvent(event, entry: entry)
        }
        byResource[key] = entry
        byIdentity[entry.identity] = entry
        attachGrantWatch(lease)
        emitState(entry)
        return try await openOrCreate(entry, key: key, initialText: initialText)
    }

    private func resolveExistingEntry(
        key: IOSDocumentResourceKey, location: IOSFileLocation,
        lease: any IOSWorkspaceAccessLease, creating initialText: String?
    ) async throws -> IOSDocumentHandle? {
        while let existing = byResource[key] {
            try Task.checkCancellation()
            guard location.accessGeneration >= existing.accessGeneration else {
                throw IOSDocumentFailure.documentChanged
            }
            if let closing = existing.closeTask {
                _ = try await closing.value
                existing.closeTask = nil
                continue
            }
            let sameAuthority = existing.accessGeneration == location.accessGeneration
                && !existing.superseded && !existing.closed && !existing.isRetiring
            if sameAuthority {
                if initialText != nil { throw IOSDocumentFailure.access(.alreadyExists) }
                do {
                    let handle = try await existing.awaitReady()
                    try Task.checkCancellation()
                    if lease !== existing.lease, !existing.coalescedLeases.contains(where: { $0 === lease }) {
                        if existing.closed { lease.release() } else { existing.coalescedLeases.append(lease) }
                    }
                    return handle
                } catch is IOSDocumentRetryOpenSignal { continue }
            }
            try await retireForReplacement(existing)
        }
        return nil
    }

    private func openOrCreate(
        _ entry: IOSDocumentEntry, key: IOSDocumentResourceKey, initialText: String?
    ) async throws -> IOSDocumentHandle {
        do {
            let text: String
            if let initialText {
                try await entry.filePort.create(snapshot: IOSDocumentTextCodec.encode(initialText))
                adoptOpenedPermission(entry.filePort.canWrite, entry: entry)
                text = initialText
            } else {
                let opened = try await entry.filePort.open()
                // Before the decoding suspends: a notice that arrives meanwhile is newer than this.
                adoptOpenedPermission(opened.canWrite, entry: entry)
                guard let decoded = await Self.decodeText(opened.data) else {
                    throw IOSDocumentFailure.access(.unsupportedType)
                }
                text = decoded
            }
            return try await finishOpeningSession(entry, initialText: text)
        } catch {
            if byResource[key] === entry { byResource[key] = nil }
            entry.filePort.setHandler(nil)
            try? await entry.filePort.close()
            if error is CancellationError {
                failOpen(entry, .unavailable, waiterError: IOSDocumentRetryOpenSignal())
                throw error
            }
            let failure = (mapped(error) as? IOSDocumentFailure) ?? .unavailable
            failOpen(entry, failure, waiterError: failure)
            throw failure
        }
    }

    private func adoptOpenedPermission(_ canWrite: Bool, entry: IOSDocumentEntry) {
        guard !entry.hasUnresolvedVersions else { return }
        entry.allowsProviderWrite = canWrite && !entry.receivedReadOnlyDuringOpen
    }

    /// A provider can report changes after capturing its open snapshot. Read each notified
    /// change before publishing the first editable session or waking another opener, up to
    /// `maximumOpeningReadbacks`: a provider that keeps reporting changes (another device
    /// or tool writing the file) must not hold the open forever. A notice still unread then
    /// starts an ordinary observation, whose barrier keeps the published session read-only
    /// until a later read matches or the editor installs it.
    /// A failed readback keeps the last verified bytes as an untouched snapshot. Created
    /// bytes count: create returns only after writing them, and a restored draft keeps its record.
    func finishOpeningSession(_ entry: IOSDocumentEntry, initialText: String) async throws -> IOSDocumentHandle {
        let text = try await runOpeningReadbacks(entry, initialText: initialText)
        try Task.checkCancellation()
        guard guardCurrentAuthority(entry, generation: entry.accessGeneration) else {
            throw IOSDocumentFailure.documentChanged
        }
        installSession(entry, text: text, canWrite: entry.allowsProviderWrite && !entry.lease.isReleased)
        if entry.externalToken == nil {
            let needsUntouchedCheck = entry.isUntouchedOpeningSnapshot
                && (entry.hasDeferredExternalChange || entry.deferredOpeningWritableNotice)
            if needsUntouchedCheck {
                startExternalRead(entry)
            } else if !entry.isUntouchedOpeningSnapshot, entry.hasDeferredExternalChange, !entry.fenced {
                entry.awaitsOpeningVerification = true
                startExternalRead(entry)
            }
        }
        entry.deferredOpeningWritableNotice = false
        guard let handle = entry.handle() else { throw IOSDocumentFailure.unavailable }
        entry.resolveOpenWaiters(with: .success(handle))
        return handle
    }

    private func runOpeningReadbacks(_ entry: IOSDocumentEntry, initialText: String) async throws -> String {
        var text = initialText
        var readbacks = 0
        while entry.hasDeferredExternalChange, !entry.fenced, readbacks < Self.maximumOpeningReadbacks,
              guardCurrentAuthority(entry, generation: entry.accessGeneration)
        {
            try Task.checkCancellation()
            readbacks += 1
            entry.hasDeferredExternalChange = false
            do {
                let read = try await coordinatedAccess.read(
                    entry.location, lease: entry.lease, operationID: UUID(), maximumByteCount: maximumExternalBytes
                )
                guard !entry.fenced else { break }
                guard let latest = await Self.decodeText(read.data) else {
                    throw IOSDocumentFailure.access(.unsupportedType)
                }
                text = latest
            } catch {
                if !entry.fenced {
                    let failure = (mapped(error) as? IOSDocumentFailure) ?? .unavailable
                    fenceUnavailable(entry, failure, openingReadbackFailed: !failure.provesMissingFile)
                }
            }
        }
        return text
    }

    func installSession(_ entry: IOSDocumentEntry, text: String, canWrite: Bool) {
        let fileKind = FileKind(url: entry.location.fileURL) ?? .markdown
        let onStats: @MainActor (DocumentSession) -> Void = { [weak self, weak entry] session in
            guard let self, let entry, byIdentity[entry.identity] === entry,
                  entry.session === session, !entry.closed
            else { return }
            emitSnapshot(entry)
        }
        entry.session = DocumentSession(
            opening: text, url: entry.location.fileURL, fileKind: fileKind, onStatisticsReady: onStats
        )
        entry.lastPersistedText = text
        entry.allowsProviderWrite = canWrite && entry.allowsProviderWrite && !entry.hasUnresolvedVersions
        watchEdits(entry)
        refreshWritableState(entry)
        emitSnapshot(entry)
    }

    func failOpen(_ entry: IOSDocumentEntry, _ failure: IOSDocumentFailure, waiterError: Error) {
        entry.allowsProviderWrite = false
        entry.fenced = true
        setState(.unavailable(accessGeneration: entry.accessGeneration, reason: failure), entry: entry)
        emit(.failed(entry.identity, operationID: UUID(), reason: failure))
        if byResource[entry.resourceKey] === entry { byResource[entry.resourceKey] = nil }
        byIdentity[entry.identity] = nil
        entry.resolveOpenWaiters(with: .failure(waiterError))
    }

    func guardCurrentAuthority(_ entry: IOSDocumentEntry, generation: UInt64) -> Bool {
        !entry.superseded && !entry.closed
            && byResource[entry.resourceKey] === entry
            && entry.accessGeneration == generation
            && leaseStillAuthorizes(entry, generation: generation)
    }

    /// Issue and completion both use this. Scripted leases only have their
    /// snapshot; a service lease also has to match the live record.
    func leaseStillAuthorizes(_ entry: IOSDocumentEntry, generation: UInt64) -> Bool {
        let lease = entry.lease
        guard !lease.isReleased, lease.grant.accessGeneration == generation,
              lease.grant.workspaceID == entry.location.workspaceID
        else { return false }
        return (lease as? IOSRetainedAccessLease)?.authorizesCapturedGeneration() ?? true
    }

    func attachGrantWatch(_ lease: any IOSWorkspaceAccessLease) {
        guard let service = (lease as? IOSRetainedAccessLease)?.accessService else { return }
        grantWatches.removeAll { watch in
            guard watch.service != nil else {
                watch.observation.cancel()
                return true
            }
            return false
        }
        guard !grantWatches.contains(where: { $0.service === service }) else { return }
        grantWatches.append(WeakGrantWatch(service: service, observation: service.observe { [weak self] event in
            guard case let .invalidated(workspaceID, _) = event, let self else { return }
            for entry in byIdentity.values
                where entry.location.workspaceID == workspaceID && entry.openFinished && entry.session != nil
            {
                entry.cloudResolution?.cancel()
                self.refreshWritableState(entry)
            }
        }))
    }

    func setState(_ state: IOSDocumentState, entry: IOSDocumentEntry) {
        entry.state = state
        emitState(entry)
    }

    func emitState(_ entry: IOSDocumentEntry) {
        emit(.stateChanged(identity: entry.identity, location: entry.location, state: entry.state))
    }

    func emitSnapshot(_ entry: IOSDocumentEntry) {
        if let snapshot = storedSnapshot(entry) { emit(.snapshotChanged(snapshot)) }
    }

    func storedSnapshot(_ entry: IOSDocumentEntry) -> IOSStoredDocumentSnapshot? {
        entry.session.map {
            IOSStoredDocumentSnapshot(
                revision: IOSDocumentRevision(documentID: entry.identity, version: $0.version),
                document: $0.snapshot, location: entry.location, state: entry.state
            )
        }
    }

    nonisolated static func decodeText(_ data: Data) async -> String? {
        guard data.count >= offMainDecodeThreshold else { return IOSDocumentTextCodec.decode(data) }
        return await Task.detached(priority: .userInitiated) { IOSDocumentTextCodec.decode(data) }.value
    }
}

@MainActor struct WeakGrantWatch {
    weak var service: IOSWorkspaceAccessService?
    let observation: any IOSObservation
}

extension IOSDocumentFailure {
    /// The read found no file: a deletion or move, even before the file presenter reports it.
    /// The snapshot can then be the only copy, so it never counts as untouched.
    var provesMissingFile: Bool {
        self == .access(.notFound)
    }
}
