import Darwin
import Foundation
import MarkdownCore
import Synchronization
import UIKit
import WorkspaceCore

/// UIDocument file presenter. `contents(forType:)` returns only the snapshot installed for the current save.
final class MarkdownUIDocument: UIDocument {
    struct ProtectedState {
        var installedSnapshot: Data?, loadedBytes: Data?, observedError: (any Error)?
        var eventHandler: (@MainActor @Sendable (IOSDocumentFileEvent) -> Void)?
    }

    let protectedState = Mutex(ProtectedState())
    private var observers: [NSObjectProtocol] = []

    override init(fileURL: URL) {
        super.init(fileURL: fileURL)
        let nc = NotificationCenter.default, movedKey = UIDocument.didMoveToWritableLocationOldURLKey
        observers = [
            nc.addObserver(forName: UIDocument.stateChangedNotification, object: self, queue: nil) {
                ($0.object as? MarkdownUIDocument)?.emit(.providerStateChanged)
            },
            nc.addObserver(forName: UIDocument.didMoveToWritableLocationNotification, object: self, queue: nil) {
                guard let doc = $0.object as? MarkdownUIDocument else { return }
                let old = ($0.userInfo?[movedKey] as? URL) ?? doc.fileURL
                doc.emit(.unexpectedRelocation(oldURL: old, newURL: doc.fileURL))
            },
        ]
    }

    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }
    func installSnapshot(_ data: Data) {
        protectedState.withLock { $0.installedSnapshot = data }
    }

    func clearSnapshot() {
        protectedState.withLock { $0.installedSnapshot = nil }
    }

    func loadedData() -> Data? {
        protectedState.withLock { $0.loadedBytes }
    }

    override func contents(forType _: String) throws -> Any {
        guard let snap = protectedState.withLock({ $0.installedSnapshot }) else { throw CocoaError(.fileWriteUnknown) }
        return snap
    }

    override func load(fromContents contents: Any, ofType _: String?) throws {
        let data: Data
        if let raw = contents as? Data {
            data = raw
        } else if let wrapper = contents as? FileWrapper {
            guard let regular = wrapper.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
            data = regular
        } else { throw CocoaError(.fileReadUnsupportedScheme) }
        guard IOSDocumentTextCodec.decode(data) != nil else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        protectedState.withLock { $0.loadedBytes = data }
    }

    override func writeContents(
        _ contents: Any, to url: URL, for saveOperation: UIDocument.SaveOperation, originalContentsURL: URL?
    ) throws {
        if saveOperation == .forCreating {
            if IOSDurableFile.existsNoFollow(url) { throw CocoaError(.fileWriteFileExists) }
            if let data = contents as? Data {
                do { try IOSDurableFile.writeExclusive(data, to: url, mode: 0o644); return
                } catch let err as POSIXError {
                    let code = err.code.rawValue
                    if code == EEXIST || code == ELOOP { throw CocoaError(.fileWriteFileExists) }
                    if [EACCES, EPERM, EROFS].contains(code) { throw CocoaError(.fileWriteNoPermission) }; throw err
                }
            }
        }
        try super.writeContents(contents, to: url, for: saveOperation, originalContentsURL: originalContentsURL)
    }

    override func autosave(completionHandler: ((Bool) -> Void)? = nil) {
        completionHandler?(true)
    }

    override func savePresentedItemChanges(completionHandler: @escaping (Error?) -> Void) {
        completionHandler(nil)
    }

    override func handleError(_ error: Error, userInteractionPermitted _: Bool) {
        protectedState.withLock { $0.observedError = error }; finishedHandlingError(error, recovered: false)
    }

    override func presentedItemDidChange() {
        super.presentedItemDidChange(); emit(.externalChange)
    }

    override func presentedItemDidGain(_ ver: NSFileVersion) {
        super.presentedItemDidGain(ver)
        emit(ver.isConflict && !ver.isResolved ? .unresolvedVersions : .externalChange)
    }

    override func presentedItemDidMove(to newURL: URL) {
        let old = fileURL; super.presentedItemDidMove(to: newURL)
        emit(.unexpectedRelocation(oldURL: old, newURL: newURL))
    }

    override func accommodatePresentedItemDeletion(completionHandler: @escaping (Error?) -> Void) {
        nonisolated(unsafe) let done = completionHandler
        super.accommodatePresentedItemDeletion { done($0) }; emit(.deleted)
    }

    private func emit(_ event: IOSDocumentFileEvent) {
        if let hdl = protectedState.withLock({ $0.eventHandler }) { Task { @MainActor in hdl(event) } }
    }
}

@MainActor
final class UIDocumentFileAdapter: IOSDocumentFilePort {
    let fileURL: URL
    private var document: MarkdownUIDocument?, cachedWritable: Bool?
    private var handler: (@MainActor @Sendable (IOSDocumentFileEvent) -> Void)?

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    var canWrite: Bool {
        guard let doc = document, !doc.documentState.contains(.closed) else { return false }
        return canEdit(doc, refresh: false)
    }

    func setHandler(_ handler: (@MainActor @Sendable (IOSDocumentFileEvent) -> Void)?) {
        self.handler = handler; installHandler()
    }

    func open() async throws -> IOSDocumentFileOpenResult {
        let doc = prepareDocument(); try await runBool(doc, .unavailable) { doc.open(completionHandler: $0) }
        guard let data = doc.protectedState.withLock({ let raw = $0.loadedBytes; $0.loadedBytes = nil; return raw })
        else { throw map(takeError(doc), fallback: .unavailable) }
        let vals = try? doc.fileURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey,
                                                             .ubiquitousItemIsDownloadingKey])
        if vals?.ubiquitousItemIsDownloading == true { throw DocErr.access(.downloading) }
        if let st = vals?.ubiquitousItemDownloadingStatus, st != .current, st != .downloaded {
            throw DocErr.access(.offline)
        }
        let inConflict = doc.documentState.contains(.inConflict)
            || !(NSFileVersion.unresolvedConflictVersionsOfItem(at: doc.fileURL) ?? []).isEmpty
        if inConflict { handler?(.unresolvedVersions) }
        return .init(data: data, canWrite: !inConflict && canEdit(doc, refresh: true))
    }

    func create(snapshot: Data) async throws {
        if IOSDurableFile.existsNoFollow(fileURL) { throw DocErr.access(.alreadyExists) }
        let doc = prepareDocument(); doc.installSnapshot(snapshot); defer { doc.clearSnapshot(); cachedWritable = nil }
        try await runBool(doc, .saveFailed) { doc.save(to: doc.fileURL, for: .forCreating, completionHandler: $0) }
    }

    func save(
        snapshot: Data, operationID _: UUID,
        completion: @escaping @MainActor @Sendable (IOSDocumentFileWriteDisposition) -> Void
    ) {
        let doc = prepareDocument()
        guard canEdit(doc, refresh: true) else { publishState(doc); completion(.failed); return }
        doc.protectedState.withLock { $0.observedError = nil; $0.installedSnapshot = snapshot }
        doc.save(to: doc.fileURL, for: .forOverwriting) { [weak self] success in
            Task { @MainActor in
                let err = self?.document.flatMap { self?.takeError($0, clearSnap: true) }
                completion(success ? .stored : (Self.isIndeterminateError(err) ? .indeterminate : .failed))
            }
        }
    }

    func close() async throws {
        guard let doc = document, !doc.documentState.contains(.closed) else { return }; defer { cachedWritable = nil }
        try await runBool(doc, .closeFailed) { doc.close(completionHandler: $0) }
    }

    private func takeError(_ doc: MarkdownUIDocument, clearSnap: Bool = false) -> (any Error)? {
        doc.protectedState.withLock { state in
            let err = state.observedError; state.observedError = nil
            if clearSnap { state.installedSnapshot = nil }; return err
        }
    }

    private func runBool(
        _ doc: MarkdownUIDocument, _ fallback: DocErr, _ run: (@escaping (Bool) -> Void) -> Void
    ) async throws {
        doc.protectedState.withLock { $0.observedError = nil }
        let ok = await withCheckedContinuation { cont in run { cont.resume(returning: $0) } }
        if !ok { throw map(takeError(doc), fallback: fallback) }
    }

    private func prepareDocument() -> MarkdownUIDocument {
        if let document { return document }
        let doc = MarkdownUIDocument(fileURL: fileURL); document = doc; installHandler(); return doc
    }

    private func installHandler() {
        document?.protectedState.withLock {
            $0.eventHandler = { [weak self] event in
                guard let self, let doc = document else { return }
                if event == .providerStateChanged { publishState(doc) } else { handler?(event) }
            }
        }
    }

    private func publishState(_ doc: MarkdownUIDocument) {
        if doc.documentState.contains(.inConflict) {
            cachedWritable = false; handler?(.unresolvedVersions)
        } else if !doc.documentState.contains(.closed) {
            handler?(.writePermissionChanged(canEdit(doc, refresh: true)))
        }
    }

    private func canEdit(_ doc: MarkdownUIDocument, refresh: Bool) -> Bool {
        if doc.documentState.contains(.inConflict) || doc.documentState.contains(.editingDisabled) {
            cachedWritable = false; return false
        }
        if !refresh, let cachedWritable { return cachedWritable }
        var url = doc.fileURL; url.removeAllCachedResourceValues()
        let ok = (try? url.resourceValues(forKeys: [.isWritableKey]).isWritable) == true; cachedWritable = ok; return ok
    }

    private func map(_ error: (any Error)?, fallback: DocErr) -> DocErr {
        guard let error else { return fallback }; let nsErr = error as NSError
        if nsErr.domain == NSCocoaErrorDomain {
            if nsErr.code == CocoaError.fileReadInapplicableStringEncoding.rawValue { return .access(.unsupportedType) }
            let mapped = FailMap.map(error)
            if [.alreadyExists, .permissionDenied, .notFound].contains(mapped) { return .access(mapped) }
        }
        return Self.isIndeterminateError(error) ? .indeterminate : fallback
    }

    private nonisolated static func isIndeterminateError(_ error: (any Error)?) -> Bool {
        guard let error else { return false }; let nsErr = error as NSError
        if nsErr.domain == NSPOSIXErrorDomain { return [EINPROGRESS, ETIMEDOUT].contains(Int32(nsErr.code)) }
        return nsErr.domain == NSCocoaErrorDomain
            && [NSXPCConnectionInterrupted, NSXPCConnectionInvalid, NSUserCancelledError].contains(nsErr.code)
    }
}

enum IOSDocumentFileWriteDisposition: Equatable, Sendable { case stored, failed, indeterminate }
struct IOSDocumentFileOpenResult: Sendable { var data: Data; var canWrite: Bool }
struct IOSDocumentRetryOpenSignal: Error {}

enum IOSDocumentFileEvent: Equatable, Sendable {
    case externalChange, deleted, providerStateChanged, unresolvedVersions, downloading, offline
    case writePermissionChanged(Bool), unexpectedRelocation(oldURL: URL, newURL: URL)
}

@MainActor
protocol IOSDocumentFilePort: AnyObject {
    var fileURL: URL { get }; var canWrite: Bool { get }
    func open() async throws -> IOSDocumentFileOpenResult; func create(snapshot: Data) async throws
    func save(snapshot: Data, operationID: UUID,
              completion: @escaping @MainActor @Sendable (IOSDocumentFileWriteDisposition) -> Void)
    func close() async throws; func setHandler(_ handler: (@MainActor @Sendable (IOSDocumentFileEvent) -> Void)?)
}

public enum IOSDocumentTextCodec {
    public static func decode(_ data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8),
              text.utf8.elementsEqual(data) else { return nil }; return text
    }

    public static func encode(_ text: String) -> Data {
        Data(text.utf8)
    }
}

public struct IOSDocumentTiming: Sendable, Equatable {
    public var autosaveDelayNanoseconds: UInt64; public var backgroundFlushNanoseconds: UInt64
    public init(autosaveDelayNanoseconds: UInt64, backgroundFlushNanoseconds: UInt64) {
        self.autosaveDelayNanoseconds = autosaveDelayNanoseconds
        self.backgroundFlushNanoseconds = backgroundFlushNanoseconds
    }

    public static let production = Self(
        autosaveDelayNanoseconds: 1_000_000_000,
        backgroundFlushNanoseconds: 5_000_000_000
    )
}

public enum IOSDocumentReloadAdmission: Equatable, Sendable {
    case installable, held, refused(IOSDocumentReloadRefusal)
}

@MainActor public protocol IOSDocumentReloadAdmitting: AnyObject {
    func reloadAdmission(for proposal: IOSDocumentReloadProposal) -> IOSDocumentReloadAdmission
}

struct IOSDocumentResourceKey: Hashable, Sendable {
    let workspaceID: UUID; let isResource: Bool; let keyBytes: Data
    init(location: FileLoc) {
        workspaceID = location.workspaceID.rawValue; isResource = location.resourceID != nil
        keyBytes = location.resourceID?.rawValue ?? Data(location.relativePath.utf8)
    }
}

@MainActor
final class IOSDocumentWriteQueue {
    private var tail: Task<Void, Never>?

    func run<V: Sendable>(_ body: @escaping @MainActor () async throws -> V) async throws -> V {
        let prev = tail
        return try await withCheckedThrowingContinuation { cont in
            tail = Task { @MainActor in
                await prev?.value; await Task.yield()
                do { try await cont.resume(returning: body()) } catch { cont.resume(throwing: error) }
            }
        }
    }

    func drain() async {
        await tail?.value
    }
}

struct IOSDocumentSaveOperation: Sendable {
    let sequence: UInt64; let operationID: UUID; let snapshotText: String; let capturedVersion: Int
    let accessGeneration: UInt64; let identity: DocID; let allowsClosing: Bool
}

@MainActor
final class IOSDocumentEntry {
    let identity: DocID, resourceKey: IOSDocumentResourceKey, queue = IOSDocumentWriteQueue()
    var openWaiters: [(UUID, CheckedContinuation<DocHandle, Error>)] = [], openError: Error?, openFinished = false
    var closing = false, isRetiring = false, closed = false, superseded = false, fenced = false, portClosed = false
    var hasUnresolvedVersions = false, allowsProviderWrite = true, receivedReadOnlyDuringOpen = false
    var hasDeferredExternalChange = false, deferredOpeningWritableNotice = false, openingReadbackFailed = false
    var awaitsOpeningVerification = false, session: DocumentSession?, location: FileLoc, accessGeneration: UInt64
    var lease: Lease, filePort: any IOSDocumentFilePort, state: IOSDocumentState, cloudResolution: Progress?
    var closeTask: Task<CloseOut, Error>?, retirementTask: Task<CloseOut, Error>?, conflictTask: Task<Void, Never>?
    var externalReadTasks: [UUID: Task<Void, Never>] = [:], textTask: Task<Void, Never>?
    var autosaveTask: Task<Void, Never>?, autosaveGeneration: UInt64 = 0, externalToken: UUID?
    var lastPersistedText: String?, inFlightText: String?, lastAcknowledgedSequence: UInt64 = 0,
        nextSequence: UInt64 = 0
    var coalescedLeases: [Lease] = [], pendingProposal: ReloadProp?, explicitReloadOperationID: UUID?
    var providerAvailabilityGeneration: UInt64 = 0, checkpoint: RecoveryRec?, durableCheckpointIDs: [UUID: Int] = [:]
    var retainedDraft: RecoveryRec?, recoveryReceipt: RecoveryRcpt?, lastAcknowledgement: SaveAck?

    init(_ id: DocID, _ key: IOSDocumentResourceKey, _ loc: FileLoc, _ lease: Lease, _ port: any IOSDocumentFilePort) {
        identity = id; resourceKey = key; location = loc; accessGeneration = loc.accessGeneration
        self.lease = lease; filePort = port; state = .opening(accessGeneration: loc.accessGeneration)
    }

    var isClosing: Bool {
        closing || isRetiring
    }

    var isUntouchedOpeningSnapshot: Bool {
        openingReadbackFailed && session?.version == 0 && session?.isDirty == false
    }

    var needsCloseRecovery: Bool {
        session?.isDirty == true || (fenced && !isUntouchedOpeningSnapshot)
    }

    func clearReload() {
        pendingProposal = nil; explicitReloadOperationID = nil
    }

    func handle() -> DocHandle? {
        session.map { .init(identity: identity, session: $0, location: location) }
    }

    func awaitReady() async throws -> DocHandle {
        try Task.checkCancellation(); if let openError { throw openError }
        if openFinished { guard let handle = handle() else { throw DocErr.unavailable }; return handle }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                if Task.isCancelled { cont.resume(throwing: CancellationError()); return }
                if let openError { cont.resume(throwing: openError); return }
                if !openFinished { openWaiters.append((waiterID, cont)); return }
                cont.resume(with: handle().map(Result.success) ?? .failure(DocErr.unavailable))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let idx = openWaiters.firstIndex(where: { $0.0 == waiterID }) else { return }
                openWaiters.remove(at: idx).1.resume(throwing: CancellationError())
            }
        }
    }

    func resolveOpenWaiters(with result: Result<DocHandle, Error>) {
        guard !openFinished else { return }
        openFinished = true; if case let .failure(error) = result { openError = error }
        let waiters = openWaiters; openWaiters = []; waiters.forEach { $0.1.resume(with: result) }
    }
}
