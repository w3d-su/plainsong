import AppKit
import Combine
import EditorKit
import Foundation
import MachO
import MarkdownCore
import PreviewKit
import SwiftUI
import UniformTypeIdentifiers
import WorkspaceKit

typealias WSFileID = WorkspaceFileSystemIdentity
typealias WSFSError = WorkspaceAnchoredFileSystemError
typealias PrepImgAuth = PreparedEditorImageAssetDocumentAuthority
typealias ExportProduct = ExportCommandProduct
typealias ExportSnap = ExportHTMLOperationSnapshot
typealias ExportRes = ExportHTMLOperationResult
typealias ExportStop = ExportHTMLStopReason
typealias EditorBindID = EditorDocumentBindingID
typealias EditorBindInst = EditorDocumentBindingInstallation
typealias EditorSrcSnap = EditorDocumentSourceSnapshot
typealias EditorDocID = EditorDocumentIdentity

protocol LastOpenedFilePersisting: AnyObject { func save(_ url: URL) throws; func restore() throws -> URL? }
extension LastOpenedFileStore: LastOpenedFilePersisting {}
protocol RecentItemPersisting: AnyObject { func save(_ url: URL) throws; func restore() throws -> [URL] }
extension RecentItemStore: RecentItemPersisting {}

protocol WorkspaceDirectoryScanning: Sendable {
    func snapshotCapture(root: URL) async throws -> WorkspaceDirectorySnapshotCapture
    func snapshotCapture(root: URL, pruning: WorkspaceScanPruning) async throws -> WorkspaceDirectorySnapshotCapture
}

extension WorkspaceDirectoryScanning {
    func snapshotCapture(root: URL, pruning _: WorkspaceScanPruning) async throws -> WorkspaceDirectorySnapshotCapture {
        try await snapshotCapture(root: root)
    }
}

extension WorkspaceDirectoryScanner: WorkspaceDirectoryScanning {}
enum WorkspaceSelectionFocus { @TaskLocal static var requestsEditorFocus = true }

@MainActor enum UnwiredContainerHook {
    static var reportOverrideForTesting: (@MainActor (StaticString, StaticString, UInt) -> Void)?
    static func report(_ hook: StaticString, fileID: StaticString, line: UInt) {
        if let ov = reportOverrideForTesting { ov(hook, fileID, line); return }
        assertionFailure("\(hook) was called before AppState connected it, from \(fileID):\(line)")
    }
}

protocol ExternalReloadApplicationPreparing: Sendable {
    func prepare(
        snapshot: WorkspaceCoherentFileSnapshot, sourceSnapshot: EditorSrcSnap
    ) async -> ExternalReloadApplicationPayload?
}

// swiftlint:disable:next type_name
struct ProductionExternalReloadApplicationPreparer: ExternalReloadApplicationPreparing {
    var willPrepare: (@Sendable () -> Void)?, didPrepare: (@Sendable () -> Void)?

    func prepare(
        snapshot: WorkspaceCoherentFileSnapshot, sourceSnapshot: EditorSrcSnap
    ) async -> ExternalReloadApplicationPayload? {
        let task = Task<ExternalReloadApplicationPayload?, Never>.detached(priority: .utility) {
            guard !Task.isCancelled else { return nil }; willPrepare?()
            guard !Task.isCancelled else { return nil }
            let trans = DocumentSessionTextTransition(sourceText: sourceSnapshot.source,
                                                      sourceRevision: sourceSnapshot.revision,
                                                      destinationText: snapshot.text)
            guard !Task.isCancelled else { return nil }
            didPrepare?()
            return ExternalReloadApplicationPayload(snapshot: snapshot, contentHash: snapshot.sha256Digest,
                                                    textTransition: trans)
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
}

struct FileWriteArtifactNotice: Identifiable, Equatable {
    var id = UUID()
    let destinationURL: URL, destinationWasCommitted: Bool, artifactState: WorkspaceFileWriteArtifactState
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.destinationURL == rhs.destinationURL && lhs.destinationWasCommitted == rhs.destinationWasCommitted
            && lhs.artifactState == rhs.artifactState
    }
}

// swiftlint:disable:next type_name
enum IndeterminateFileWriteReconciliationState: Equatable { case symbolicLink, notRegularFile, unreadable }
// swiftlint:disable:next type_name
struct IndeterminateFileWriteReconciliationPrompt: Equatable {
    let fileURL: URL, state: IndeterminateFileWriteReconciliationState
}

struct AppStateUserVisibleError: Identifiable {
    let id = UUID(); let title: String, message: String; var showWindow: (@MainActor () -> Void)?
}

struct WorkspaceTrashCleanupNotice: Identifiable, Equatable {
    let id = UUID(); let stagingLocation: FSLocation
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.stagingLocation == rhs.stagingLocation
    }
}

enum WorkspaceMutationRecoveryBannerPlacement: Equatable { case global, editor, hidden }
enum DeferredExternalChangeResolution: Equatable { case reload, keepMine }

struct RetiredEditorDocumentSession {
    let canonicalURL: URL, session: DocumentSession
    var bindingIDs: Set<EditorBindID>, awaitingInstallations: Set<EditorBindInst>
    var securityScopedAuthorityOwners: [RetiredWorkspaceAuthorityOwner]
}

struct ExternalResolutionIntentCapture: Equatable {
    let intent: DeferredExternalChangeResolution, sourceSnapshot: EditorSrcSnap; var diskEventGeneration: UInt64
}

final class RetiredWorkspaceAuthorityOwner: @unchecked Sendable {
    let authority: SecurityScopedResourceAccess
    private let lock = NSLock()
    private var dependentSessions: Set<ObjectIdentifier> = [], isStopped = false
    init(authority: SecurityScopedResourceAccess) {
        self.authority = authority
    }

    deinit { stop() }
    var hasStopped: Bool {
        lock.withLock { isStopped }
    }

    var dependentSessionCount: Int {
        lock.withLock { dependentSessions.count }
    }

    func retain(_ ses: DocumentSession) {
        lock.withLock { if !isStopped { dependentSessions.insert(ObjectIdentifier(ses)) } }
    }

    func release(_ ses: DocumentSession) {
        stopIf { dependentSessions.remove(ObjectIdentifier(ses)); return dependentSessions.isEmpty }
    }

    func stopIfUnused() {
        stopIf { dependentSessions.isEmpty }
    }

    func stop() {
        stopIf { dependentSessions.removeAll(); return true }
    }

    private func stopIf(_ check: () -> Bool) {
        let now = lock.withLock { guard check(), !isStopped else { return false }; isStopped = true; return true }
        if now { authority.stop() }
    }
}

enum AppStateError: LocalizedError {
    case unsupportedFile(URL), missingFile(URL), unresolvedExternalChange(URL), invalidSessionIdentity(URL)
    case duplicateSessionOwnership(URL), pendingEditorSource(URL), unsafeWriteTarget(URL)
    case workspaceMutationInProgress(URL), workspaceMutationRecoveryUnavailable(URL)
    case unsavedChangesPreventTermination(URL), recoveryDestinationConflictsOriginal(URL), windowFileOpenRefused

    var errorDescription: String? {
        switch self {
        case let .unsupportedFile(url): "\(url.lastPathComponent) is not a supported Markdown file."
        case let .missingFile(url): "\(url.lastPathComponent) is no longer on disk. Save a copy or close it."
        case let .unresolvedExternalChange(url):
            "\(url.lastPathComponent) changed on disk. Choose Reload or Keep mine before saving."
        case let .invalidSessionIdentity(url):
            "The cached editor session for \(url.lastPathComponent) no longer matches that file."
        case let .duplicateSessionOwnership(url): "More than one editor session owns \(url.lastPathComponent)."
        case let .pendingEditorSource(url): "\(url.lastPathComponent) still has editor input waiting to synchronize."
        case let .unsafeWriteTarget(url):
            "\(url.lastPathComponent) no longer refers to the file owned by this editor session."
        case let .workspaceMutationInProgress(url):
            "\(url.lastPathComponent) is being moved. Wait for the workspace operation to finish."
        case let .workspaceMutationRecoveryUnavailable(url):
            "Saved recovery information for \(url.lastPathComponent) could not be loaded. "
                + "Stop tracking the unreadable recovery before reading or writing files."
        case let .unsavedChangesPreventTermination(url):
            "\(url.lastPathComponent) still has changes that are not safely saved or recovered."
        case let .recoveryDestinationConflictsOriginal(url):
            "Choose a different name or folder for the recovery copy; "
                + "\(url.lastPathComponent) may belong to another file."
        case .windowFileOpenRefused: "This window cannot open files. Use the existing window."
        }
    }
}

/// Per-window façade over `WindowState` and `WorkspaceRootContext` sharing one `AppDocumentRegistry`.
@MainActor final class AppState: ObservableObject {
    typealias UserVisibleError = AppStateUserVisibleError
    struct ExternalChangePrompt: Identifiable, Equatable { let id = UUID(); let fileURL: URL }
    struct MissingFilePrompt: Identifiable, Equatable { let id = UUID(); let fileURL: URL }

    let windowState: WindowState, registry: AppDocumentRegistry
    var workspaceRootContext: WorkspaceRootContext
    private var containerChangeCancellables: [AnyCancellable] = []

    var shownSession: DocumentSession {
        get { windowState.shownSession } set { windowState.shownSession = newValue }
    }

    var workspaceRootURL: URL? {
        get { windowState.workspaceRootURL } _modify { yield &windowState.workspaceRootURL }
    }

    var workspaceTree: WorkspaceFileTree? {
        get { windowState.workspaceTree } _modify { yield &windowState.workspaceTree }
    }

    var editorFindHost: EditorFindHost {
        windowState.editorFindHost
    }

    var preferences: PlainsongPreferences {
        registry.preferences
    }

    var layoutMode: EditorLayoutMode {
        get { windowState.layoutMode } set { windowState.layoutMode = newValue }
    }

    func storeLayoutMode(_ mode: EditorLayoutMode) {
        layoutMode = mode
    }

    var wysiwygFallbackMessage: String? {
        get { windowState.wysiwygFallbackMessage } set { windowState.wysiwygFallbackMessage = newValue }
    }

    var editorFocusRequestID: Int {
        get { windowState.editorFocusRequestID } set { windowState.editorFocusRequestID = newValue }
    }

    var isWYSIWYGMechanismHealthy: Bool {
        get { registry.isWYSIWYGMechanismHealthy } set { registry.isWYSIWYGMechanismHealthy = newValue }
    }

    @discardableResult func presentError(title: String, _ body: () throws -> Void) -> Bool {
        do { try body(); return true } catch { present(error, title: title); return false }
    }

    init(
        shownSession: DocumentSession = DocumentSession(),
        fileStore: MarkdownFileStore = MarkdownFileStore(),
        coherentFileReader: any WorkspaceCoherentFileReading = WorkspaceCoherentFileReader(),
        externalReloadApplicationPreparer: any ExternalReloadApplicationPreparing =
            ProductionExternalReloadApplicationPreparer(),
        lastOpenedFileStore: any LastOpenedFilePersisting = LastOpenedFileStore(),
        recentItemStore: any RecentItemPersisting = RecentItemStore(),
        directoryScanner: any WorkspaceDirectoryScanning = WorkspaceDirectoryScanner(),
        workspaceSearchStreamProvider: any WorkspaceSearchStreamProviding = WorkspaceSearchService(),
        workspaceSearchLimits: WorkspaceSearchLimits = .init(),
        workspaceSearchDebounceNanoseconds: UInt64 = 200_000_000,
        workspaceImageThumbnailProvider: any WorkspaceImageThumbnailLoading = WorkspaceImageThumbnailProvider(),
        fileOperations: WorkspaceFileOperations = WorkspaceFileOperations(),
        workspaceMutationOperationRecoveryStore: (any WorkspaceOperationRecoveryPersisting)? = nil,
        workspaceMutationTextRecoveryStore: (any WorkspaceMutationTextRecoveryPersisting)? = nil,
        reportedTrashBookmarkAccess: any ReportedTrashBookmarkAccessing = ProductionReportedTrashBookmarkAccess(),
        shouldRestoreLastOpenedFile: Bool = !AppState.isRunningUnderXCTest,
        userDefaults: UserDefaults = .standard
    ) {
        let thumbAdapter = WorkspaceEditorImageThumbnailAdapter(provider: workspaceImageThumbnailProvider)
        workspaceRootContext = WorkspaceRootContext(); let isTest = Self.isRunningUnderXCTest
        let opStore = workspaceMutationOperationRecoveryStore
            ?? (isTest ? TransientMutationOperationStore() : WorkspaceMutationOperationRecoveryStore())
        let textStore = workspaceMutationTextRecoveryStore
            ?? (isTest ? TransientMutationTextStore() : WorkspaceMutationTextRecoveryStore())
        let preferences = PlainsongPreferences(userDefaults: userDefaults)
        let restored = Self.restoreLayoutMode(from: userDefaults,
                                              isExperimentalWYSIWYGEnabled: preferences.experimentalWYSIWYGEnabled)
        registry = AppDocumentRegistry(
            fileStore: fileStore, coherentFileReader: coherentFileReader,
            externalReloadApplicationPreparer: externalReloadApplicationPreparer,
            lastOpenedFileStore: lastOpenedFileStore, recentItemStore: recentItemStore,
            directoryScanner: directoryScanner, workspaceSearchStreamProvider: workspaceSearchStreamProvider,
            workspaceSearchLimits: workspaceSearchLimits,
            workspaceSearchDebounceNanoseconds: workspaceSearchDebounceNanoseconds,
            editorImageThumbnailAdapter: thumbAdapter, fileOperations: fileOperations,
            workspaceMutationOperationRecoveryStore: opStore, workspaceMutationTextRecoveryStore: textStore,
            reportedTrashBookmarkAccess: reportedTrashBookmarkAccess,
            shouldRestoreLastOpenedFile: shouldRestoreLastOpenedFile, userDefaults: userDefaults,
            preferences: preferences
        )
        windowState = WindowState(shownSession: shownSession, layoutMode: restored.mode,
                                  wysiwygFallbackMessage: restored.fallbackMessage,
                                  replaceAuthority: registry.replaceAuthority)
        finishConnecting(registerWindow: true, admitsFileOperations: true)
    }

    init(sharing registry: AppDocumentRegistry, admitsFileOperations: Bool) {
        self.registry = registry; workspaceRootContext = WorkspaceRootContext()
        let restored = Self.restoreLayoutMode(
            from: registry.userDefaults, isExperimentalWYSIWYGEnabled: registry.preferences.experimentalWYSIWYGEnabled
        )
        windowState = WindowState(shownSession: DocumentSession(), layoutMode: restored.mode,
                                  wysiwygFallbackMessage: restored.fallbackMessage,
                                  replaceAuthority: registry.replaceAuthority)
        finishConnecting(registerWindow: admitsFileOperations, admitsFileOperations: admitsFileOperations)
    }

    func makeSiblingFacade(admitsFileOperations: Bool) -> AppState {
        AppState(sharing: registry, admitsFileOperations: admitsFileOperations)
    }

    private func finishConnecting(registerWindow: Bool, admitsFileOperations: Bool) {
        wire(windowState); if registerWindow { registry.register(windowState) }
        connectWorkspaceRootContext()
        containerChangeCancellables = [
            windowState.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() },
            registry.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() },
        ]
        WindowOpenAdmission.set(windowState, admits: admitsFileOperations); KeyWindowRouter.shared.track(self)
        registry.onEditorReplaceAuthorityInputChange = { [weak registry] fileID, line in
            guard let registry else { return }
            let peers = KeyWindowRouter.shared.facades(in: registry)
            guard let first = peers.first else { registry.replaceAuthority.advance(fileID: fileID, line: line); return }
            first.noteEditorReplaceAuthorityInputDidChange(fileID: fileID, line: line)
            peers.dropFirst().forEach { $0.scheduleStaleEditorReplaceBlockedStatusCheck() }
        }
        if registry.preferences.onChange == nil {
            registry.preferences.onChange = { [weak registry] in
                guard let registry else { return }
                KeyWindowRouter.shared.facades(in: registry).forEach { $0.handlePreferencesChanged() }
            }
        }
        observeCurrentDocument()
        if admitsFileOperations { retainUnanchoredManagedSessionOwnership(for: shownSession) }
    }

    private func wire(_ window: WindowState) {
        window.onEditorReplaceAuthorityInputChange = { [weak self] fid, line in
            self?.noteEditorReplaceAuthorityInputDidChange(fileID: fid, line: line)
        }
        window.onExportHTMLContextChange = { [weak self] reason, _, _ in self?.noteExportHTMLContextChange(reason) }
    }

    func connect(_ window: WindowState) {
        wire(window); registry.register(window)
    }
}

extension AppState {
    static let isRunningUnderXCTest: Bool = {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil else { return false }
        return (0 ..< _dyld_image_count()).contains { idx in
            _dyld_get_image_name(idx).map { String(cString: $0).hasSuffix("/libXCTestBundleInject.dylib") } == true
        }
    }()

    static let layoutModeDefaultsKey = "Plainsong.layout.mode"
    static let legacyPreviewVisibleDefaultsKey = "Plainsong.preview.isVisible"

    private static func restoreLayoutMode(
        from userDefaults: UserDefaults, isExperimentalWYSIWYGEnabled: Bool
    ) -> (mode: EditorLayoutMode, fallbackMessage: String?) {
        if let raw = userDefaults.string(forKey: layoutModeDefaultsKey),
           let persisted = EditorLayoutMode(rawValue: raw)
        {
            guard persisted != .wysiwyg || isExperimentalWYSIWYGEnabled else {
                let msg = "Experimental WYSIWYG is disabled; falling back to source-only layout "
                    + "without changing source text."
                userDefaults.set(EditorLayoutMode.sourceOnly.rawValue, forKey: layoutModeDefaultsKey)
                NSLog("[Plainsong] %@", msg); return (.sourceOnly, msg)
            }
            return (persisted, nil)
        }
        let migrated: EditorLayoutMode = (userDefaults.object(forKey: legacyPreviewVisibleDefaultsKey) as? Bool)
            .map { $0 ? .sourcePreview : .sourceOnly } ?? .sourceOnly
        userDefaults.set(migrated.rawValue, forKey: layoutModeDefaultsKey)
        userDefaults.removeObject(forKey: legacyPreviewVisibleDefaultsKey); return (migrated, nil)
    }
}
