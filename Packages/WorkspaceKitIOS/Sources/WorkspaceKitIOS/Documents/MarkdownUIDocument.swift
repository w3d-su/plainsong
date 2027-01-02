import Darwin
import Foundation
import Synchronization
import UIKit

/// UIDocument file presenter. `contents(forType:)` returns only the snapshot installed for
/// the current save, never reading a live editor buffer.
final class MarkdownUIDocument: UIDocument {
    private struct ProtectedState {
        var installedSnapshot: Data?
        var loadedBytes: Data?
        var observedError: (any Error)?
        var eventHandler: (@MainActor @Sendable (IOSDocumentFileEvent) -> Void)?
    }

    private let protectedState = Mutex(ProtectedState())
    private var stateObserver: NSObjectProtocol?
    private var relocationObserver: NSObjectProtocol?

    override init(fileURL: URL) {
        super.init(fileURL: fileURL)
        stateObserver = NotificationCenter.default.addObserver(
            forName: UIDocument.stateChangedNotification, object: self, queue: nil
        ) { notification in
            guard let document = notification.object as? MarkdownUIDocument else { return }
            document.emit(.providerStateChanged)
        }
        relocationObserver = NotificationCenter.default.addObserver(
            forName: UIDocument.didMoveToWritableLocationNotification, object: self, queue: nil
        ) { notification in
            guard let document = notification.object as? MarkdownUIDocument else { return }
            let oldURL = notification.userInfo?[UIDocument.didMoveToWritableLocationOldURLKey] as? URL
            document.emit(.unexpectedRelocation(oldURL: oldURL ?? document.fileURL, newURL: document.fileURL))
        }
    }

    deinit {
        if let stateObserver { NotificationCenter.default.removeObserver(stateObserver) }
        if let relocationObserver { NotificationCenter.default.removeObserver(relocationObserver) }
    }

    func setEventHandler(_ handler: (@MainActor @Sendable (IOSDocumentFileEvent) -> Void)?) {
        protectedState.withLock { $0.eventHandler = handler }
    }

    func installSnapshot(_ data: Data) {
        protectedState.withLock { $0.installedSnapshot = data }
    }

    func clearSnapshot() {
        protectedState.withLock { $0.installedSnapshot = nil }
    }

    func loadedData() -> Data? {
        protectedState.withLock { $0.loadedBytes }
    }

    func clearError() {
        protectedState.withLock { $0.observedError = nil }
    }

    func takeLoadedData() -> Data? {
        protectedState.withLock { state in
            let data = state.loadedBytes
            state.loadedBytes = nil
            return data
        }
    }

    func takeError() -> (any Error)? {
        protectedState.withLock { state in
            let err = state.observedError
            state.observedError = nil
            return err
        }
    }

    override func contents(forType _: String) throws -> Any {
        guard let snapshot = protectedState.withLock({ $0.installedSnapshot }) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return snapshot
    }

    override func load(fromContents contents: Any, ofType _: String?) throws {
        let data: Data
        if let raw = contents as? Data {
            data = raw
        } else if let wrapper = contents as? FileWrapper {
            guard let regular = wrapper.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
            data = regular
        } else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        guard IOSDocumentTextCodec.decode(data) != nil else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        protectedState.withLock { $0.loadedBytes = data }
    }

    override func writeContents(
        _ contents: Any, to url: URL, for saveOperation: UIDocument.SaveOperation, originalContentsURL: URL?
    ) throws {
        if saveOperation == .forCreating {
            if IOSDurableFile.existsNoFollow(url) { throw CocoaError(.fileWriteFileExists) }
            if let data = contents as? Data {
                do {
                    try IOSDurableFile.writeExclusive(data, to: url, mode: 0o644)
                    return
                } catch let err as POSIXError {
                    let code = err.code.rawValue
                    if code == EEXIST || code == ELOOP { throw CocoaError(.fileWriteFileExists) }
                    if code == EACCES || code == EPERM || code == EROFS { throw CocoaError(.fileWriteNoPermission) }
                    throw err
                }
            }
        }
        try super.writeContents(contents, to: url, for: saveOperation, originalContentsURL: originalContentsURL)
    }

    /// Close and file coordination must not pull live text. The store writes snapshots itself.
    override func autosave(completionHandler: ((Bool) -> Void)? = nil) {
        completionHandler?(true)
    }

    override func savePresentedItemChanges(completionHandler: @escaping (Error?) -> Void) {
        completionHandler(nil)
    }

    override func handleError(_ error: Error, userInteractionPermitted _: Bool) {
        protectedState.withLock { $0.observedError = error }
        finishedHandlingError(error, recovered: false)
    }

    override func presentedItemDidChange() {
        super.presentedItemDidChange()
        emit(.externalChange)
    }

    override func presentedItemDidGain(_ version: NSFileVersion) {
        super.presentedItemDidGain(version)
        emit(version.isConflict && !version.isResolved ? .unresolvedVersions : .externalChange)
    }

    override func presentedItemDidMove(to newURL: URL) {
        let oldURL = fileURL
        super.presentedItemDidMove(to: newURL)
        emit(.unexpectedRelocation(oldURL: oldURL, newURL: newURL))
    }

    override func accommodatePresentedItemDeletion(completionHandler: @escaping (Error?) -> Void) {
        nonisolated(unsafe) let finish = completionHandler
        super.accommodatePresentedItemDeletion { finish($0) }
        emit(.deleted)
    }

    private func emit(_ event: IOSDocumentFileEvent) {
        guard let handler = protectedState.withLock({ $0.eventHandler }) else { return }
        Task { @MainActor in handler(event) }
    }
}

/// Production file port wrapping `MarkdownUIDocument`.
@MainActor
final class UIDocumentFileAdapter: IOSDocumentFilePort {
    let fileURL: URL
    private var document: MarkdownUIDocument?
    private var handler: (@MainActor @Sendable (IOSDocumentFileEvent) -> Void)?
    private var cachedWritable: Bool?

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    var canWrite: Bool {
        guard let document, !document.documentState.contains(.closed) else { return false }
        return canEdit(document, refresh: false)
    }

    func setHandler(_ handler: (@MainActor @Sendable (IOSDocumentFileEvent) -> Void)?) {
        self.handler = handler
        installHandler()
    }

    func open() async throws -> IOSDocumentFileOpenResult {
        let document = prepareDocument()
        document.clearError()
        let success = await withCheckedContinuation { continuation in
            document.open { continuation.resume(returning: $0) }
        }
        guard success, let data = document.takeLoadedData() else {
            throw map(document.takeError(), fallback: .unavailable)
        }
        try rejectPlaceholder(at: document.fileURL)
        let inConflict = document.documentState.contains(.inConflict)
            || !(NSFileVersion.unresolvedConflictVersionsOfItem(at: document.fileURL) ?? []).isEmpty
        if inConflict { handler?(.unresolvedVersions) }
        return IOSDocumentFileOpenResult(data: data, canWrite: !inConflict && canEdit(document, refresh: true))
    }

    func create(snapshot: Data) async throws {
        if IOSDurableFile.existsNoFollow(fileURL) { throw IOSDocumentFailure.access(.alreadyExists) }
        let document = prepareDocument()
        document.clearError()
        document.installSnapshot(snapshot)
        let success = await withCheckedContinuation { continuation in
            document.save(to: document.fileURL, for: .forCreating) { continuation.resume(returning: $0) }
        }
        document.clearSnapshot()
        cachedWritable = nil
        guard success else { throw map(document.takeError(), fallback: .saveFailed) }
    }

    func save(
        snapshot: Data, operationID _: UUID,
        completion: @escaping @MainActor @Sendable (IOSDocumentFileWriteDisposition) -> Void
    ) {
        let document = prepareDocument()
        guard canEdit(document, refresh: true) else {
            publishState(document)
            completion(.failed)
            return
        }
        document.clearError()
        document.installSnapshot(snapshot)
        document.save(to: document.fileURL, for: .forOverwriting) { [weak self] success in
            Task { @MainActor in
                let error = self?.document?.takeError()
                self?.document?.clearSnapshot()
                let disposition: IOSDocumentFileWriteDisposition = if success {
                    .stored
                } else if Self.isIndeterminateError(error) {
                    .indeterminate
                } else {
                    .failed
                }
                completion(disposition)
            }
        }
    }

    func close() async throws {
        guard let document, !document.documentState.contains(.closed) else { return }
        document.clearError()
        let success = await withCheckedContinuation { continuation in
            document.close { continuation.resume(returning: $0) }
        }
        cachedWritable = nil
        if !success { throw map(document.takeError(), fallback: .closeFailed) }
    }

    private func prepareDocument() -> MarkdownUIDocument {
        if let document { return document }
        let doc = MarkdownUIDocument(fileURL: fileURL)
        document = doc
        installHandler()
        return doc
    }

    private func rejectPlaceholder(at url: URL) throws {
        let values = try? url.resourceValues(
            forKeys: [.ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey]
        )
        if values?.ubiquitousItemIsDownloading == true { throw IOSDocumentFailure.access(.downloading) }
        if let status = values?.ubiquitousItemDownloadingStatus, status != .current, status != .downloaded {
            throw IOSDocumentFailure.access(.offline)
        }
    }

    private func installHandler() {
        document?.setEventHandler { [weak self] event in
            guard let self, let document else { return }
            if event == .providerStateChanged { publishState(document) } else { handler?(event) }
        }
    }

    private func publishState(_ document: MarkdownUIDocument) {
        if document.documentState.contains(.inConflict) {
            cachedWritable = false
            handler?(.unresolvedVersions)
        } else if !document.documentState.contains(.closed) {
            handler?(.writePermissionChanged(canEdit(document, refresh: true)))
        }
    }

    private func canEdit(_ document: MarkdownUIDocument, refresh: Bool) -> Bool {
        guard !document.documentState.contains(.inConflict),
              !document.documentState.contains(.editingDisabled)
        else {
            cachedWritable = false
            return false
        }
        if !refresh, let cachedWritable { return cachedWritable }
        var url = document.fileURL
        url.removeAllCachedResourceValues()
        let writable = (try? url.resourceValues(forKeys: [.isWritableKey]).isWritable) == true
        cachedWritable = writable
        return writable
    }

    private func map(_ error: (any Error)?, fallback: IOSDocumentFailure) -> IOSDocumentFailure {
        guard let error else { return fallback }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case CocoaError.fileWriteFileExists.rawValue: return .access(.alreadyExists)
            case CocoaError.fileReadNoPermission.rawValue,
                 CocoaError.fileWriteNoPermission.rawValue: return .access(.permissionDenied)
            case CocoaError.fileReadNoSuchFile.rawValue: return .access(.notFound)
            case CocoaError.fileReadInapplicableStringEncoding.rawValue: return .access(.unsupportedType)
            default: break
            }
        }
        return Self.isIndeterminateError(error) ? .indeterminate : fallback
    }

    private nonisolated static func isIndeterminateError(_ error: (any Error)?) -> Bool {
        guard let error else { return false }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            let code = Int32(nsError.code)
            return code == EINPROGRESS || code == ETIMEDOUT
        }
        if nsError.domain == NSCocoaErrorDomain {
            return nsError.code == NSXPCConnectionInterrupted
                || nsError.code == NSXPCConnectionInvalid
                || nsError.code == NSUserCancelledError
        }
        return false
    }
}
