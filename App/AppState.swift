import AppKit
import Combine
import EditorKit
import MachO
import MarkdownCore
import SwiftUI
import UniformTypeIdentifiers
import WorkspaceKit

/// Per-window façade over `WindowState` and `WorkspaceRootContext` sharing one `AppDocumentRegistry`.
@MainActor
final class AppState: ObservableObject {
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

    private(set) var layoutMode: EditorLayoutMode {
        get { windowState.layoutMode } set { windowState.layoutMode = newValue }
    }

    private(set) var wysiwygFallbackMessage: String? {
        get { windowState.wysiwygFallbackMessage }
        set { windowState.wysiwygFallbackMessage = newValue }
    }

    private(set) var editorFocusRequestID: Int {
        get { windowState.editorFocusRequestID }
        set { windowState.editorFocusRequestID = newValue }
    }

    private(set) var isWYSIWYGMechanismHealthy: Bool {
        get { registry.isWYSIWYGMechanismHealthy }
        set { registry.isWYSIWYGMechanismHealthy = newValue }
    }

    func storeLayoutMode(_ mode: EditorLayoutMode) {
        layoutMode = mode
    }

    func storeWYSIWYGFallbackMessage(_ message: String?) {
        wysiwygFallbackMessage = message
    }

    func storeEditorFocusRequestID(_ identifier: Int) {
        editorFocusRequestID = identifier
    }

    func storeWYSIWYGMechanismHealthy(_ isHealthy: Bool) {
        isWYSIWYGMechanismHealthy = isHealthy
    }

    @discardableResult
    func presentError(title: String, _ body: () throws -> Void) -> Bool {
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
        workspaceRootContext = WorkspaceRootContext()
        let opStore = workspaceMutationOperationRecoveryStore
            ??
            (Self
                .isRunningUnderXCTest ? TransientMutationOperationStore() : WorkspaceMutationOperationRecoveryStore())
        let textStore = workspaceMutationTextRecoveryStore
            ?? (Self.isRunningUnderXCTest ? TransientMutationTextStore() : WorkspaceMutationTextRecoveryStore())
        let preferences = PlainsongPreferences(userDefaults: userDefaults)
        let restoredLayout = Self.restoreLayoutMode(
            from: userDefaults, isExperimentalWYSIWYGEnabled: preferences.experimentalWYSIWYGEnabled
        )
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
        windowState = WindowState(
            shownSession: shownSession, layoutMode: restoredLayout.mode,
            wysiwygFallbackMessage: restoredLayout.fallbackMessage, replaceAuthority: registry.replaceAuthority
        )
        finishConnecting(registerWindow: true, admitsFileOperations: true)
    }

    init(sharing registry: AppDocumentRegistry, admitsFileOperations: Bool) {
        self.registry = registry; workspaceRootContext = WorkspaceRootContext()
        let restored = Self.restoreLayoutMode(
            from: registry.userDefaults, isExperimentalWYSIWYGEnabled: registry.preferences.experimentalWYSIWYGEnabled
        )
        windowState = WindowState(
            shownSession: DocumentSession(), layoutMode: restored.mode,
            wysiwygFallbackMessage: restored.fallbackMessage, replaceAuthority: registry.replaceAuthority
        )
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
        WindowOpenAdmission.set(windowState, admits: admitsFileOperations)
        KeyWindowRouter.shared.track(self)
        installSharedRegistryHook(); installPreferencesFanoutIfNeeded(); observeCurrentDocument()
        if admitsFileOperations { retainUnanchoredManagedSessionOwnership(for: shownSession) }
    }

    private func installSharedRegistryHook() {
        registry.onEditorReplaceAuthorityInputChange = { [weak registry] fileID, line in
            guard let registry else { return }
            let peers = KeyWindowRouter.shared.facades(in: registry)
            guard let first = peers.first else { registry.replaceAuthority.advance(fileID: fileID, line: line); return }
            first.noteEditorReplaceAuthorityInputDidChange(fileID: fileID, line: line)
            for peer in peers.dropFirst() {
                peer.scheduleStaleEditorReplaceBlockedStatusCheck()
            }
        }
    }

    private func installPreferencesFanoutIfNeeded() {
        guard registry.preferences.onChange == nil else { return }
        registry.preferences.onChange = { [weak registry] in
            guard let registry else { return }
            for facade in KeyWindowRouter.shared.facades(in: registry) {
                facade.handlePreferencesChanged()
            }
        }
    }

    private func wire(_ window: WindowState) {
        window.onEditorReplaceAuthorityInputChange = { [weak self] in self?.noteEditorReplaceAuthorityInputDidChange(
            fileID: $0,
            line: $1
        ) }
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
        userDefaults.removeObject(forKey: legacyPreviewVisibleDefaultsKey)
        return (migrated, nil)
    }
}
