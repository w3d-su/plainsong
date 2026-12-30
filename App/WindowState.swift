import AppKit
import Combine
import EditorKit
import MarkdownCore
import WorkspaceKit

extension URL {
    func matchesPath(_ other: URL) -> Bool {
        isFileURL && other.isFileURL
            && path(percentEncoded: false).utf8.elementsEqual(other.path(percentEncoded: false).utf8)
    }
}

/// Window-scoped state (`docs/window-state-gates.md` §3.2).
@MainActor
final class WindowState: ObservableObject {
    var onEditorReplaceAuthorityInputChange: @MainActor (StaticString, UInt) -> Void = { fileID, line in
        UnwiredContainerHook.report("WindowState.onEditorReplaceAuthorityInputChange", fileID: fileID, line: line)
    }

    var onExportHTMLContextChange: @MainActor (ExportHTMLStopReason, StaticString, UInt) -> Void = { _, fileID, line in
        UnwiredContainerHook.report("WindowState.onExportHTMLContextChange", fileID: fileID, line: line)
    }

    @Published var currentDocument: DocumentSession {
        didSet {
            noteEditorReplaceAuthorityInputDidChange()
            if oldValue !== currentDocument { onExportHTMLContextChange(.documentChanged, #fileID, #line) }
        }
    }

    @Published var layoutMode: EditorLayoutMode
    @Published var workspaceRootURL: URL? {
        didSet { if oldValue != workspaceRootURL { onExportHTMLContextChange(.workspaceChanged, #fileID, #line) } }
    }

    @Published var workspaceTree: WorkspaceFileTree?
    @Published var workspaceTreeRevealRequest: UInt64 = 0
    @Published var workspaceSearchState = WorkspaceSearchState()
    @Published var workspaceSearchUI = WorkspaceSearchUIState()
    @Published var workspaceSearchFocusKeyEpoch: UInt64 = 0
    @Published var editorNavigationCommand: EditorNavigationCommand?
    @Published var showAllFiles = false
    @Published var completionWorkspace: CompletionWorkspace = .empty
    @Published var presentedError: AppStateUserVisibleError?
    @Published var exportHTMLStatus: ExportHTMLStatus? {
        didSet {
            ExportHTMLStatusBanner.announce(exportHTMLStatus, previous: oldValue,
                                            post: exportHTMLOperations.announcementPoster)
        }
    }

    @Published var externalChangePrompt: AppState.ExternalChangePrompt? {
        didSet { noteEditorReplaceAuthorityInputDidChange() }
    }

    @Published var missingFilePrompt: AppState.MissingFilePrompt? {
        didSet { noteEditorReplaceAuthorityInputDidChange() }
    }

    // swiftlint:disable:next identifier_name
    @Published var indeterminateFileWriteReconciliationPrompt: IndeterminateFileWriteReconciliationPrompt?
    @Published var wysiwygFallbackMessage: String?
    @Published var editorFocusRequestID = 0 {
        didSet { noteEditorReplaceAuthorityInputDidChange() }
    }

    var workspaceSearchFocusKeyWindowCheck: ((NSWindow) -> Bool)?
    let workspaceSidebarHiddenWindows = NSHashTable<NSWindow>.weakObjects(), editorFindHost: EditorFindHost
    var workspaceSearchPostActivationHook: (@MainActor () throws -> Void)?
    var workspaceSearchTask: Task<Void, Never>?; var workspaceSearchEditRefresh = WorkspaceSearchEditRefresh()
    var workspaceSearchTaskToken: UUID?; var workspaceSearchQueryGeneration: UInt64 = 0
    var workspaceSearchRefreshIntent: WorkspaceSearchRefreshIntent?
    let editorNavigationChannel = EditorNavigationChannelState()
    var completionWorkspaceTask: Task<Void, Never>?; var completionWorkspaceBaseCache: CompletionWorkspaceBaseCache?
    var documentChangeCancellable: AnyCancellable?; var exportHTMLOperations = ExportHTMLOperationRegistry()

    init(
        shownSession: DocumentSession, layoutMode: EditorLayoutMode,
        wysiwygFallbackMessage: String?, replaceAuthority: EditorReplaceAuthorityState
    ) {
        currentDocument = shownSession; self.layoutMode = layoutMode
        self.wysiwygFallbackMessage = wysiwygFallbackMessage
        editorFindHost = EditorFindHost(replaceAuthority: replaceAuthority)
    }

    deinit {
        completionWorkspaceTask?.cancel(); workspaceSearchTask?.cancel(); workspaceSearchEditRefresh.task?.cancel()
    }

    var shownSession: DocumentSession {
        get { currentDocument }
        set { currentDocument = newValue }
    }

    var saveBlockingPromptURLs: [URL] {
        [externalChangePrompt?.fileURL, missingFilePrompt?.fileURL].compactMap(\.self)
    }

    func clearFilePrompts(matching predicate: (URL) -> Bool) {
        if let url = externalChangePrompt?.fileURL, predicate(url) { externalChangePrompt = nil }
        if let url = missingFilePrompt?.fileURL, predicate(url) { missingFilePrompt = nil }
    }

    func clearAllFilePrompts() {
        externalChangePrompt = nil; missingFilePrompt = nil
    }

    func noteEditorReplaceAuthorityInputDidChange(fileID: StaticString = #fileID, line: UInt = #line) {
        onEditorReplaceAuthorityInputChange(fileID, line)
    }
}

@MainActor
final class EditorNavigationChannelState {
    var generation: UInt64 = 0; var lastWorkspaceSearchNavigationID: UInt64?
    #if DEBUG
        var writeHistory: [String] = []
    #endif
}

@MainActor
extension AppState {
    func refreshWorkspaceWatcherEventFilter() {
        guard let root = workspaceRootURL, let watcher = workspaceRootContext.workspaceWatcher else { return }
        watcher.setEventPathFilter(.init(rootURL: root, pruning: workspaceScanPruning(root: root)))
    }

    static func pathSpellings(of url: URL) -> Set<String> {
        Set([url.standardizedFileURL, url.resolvingSymlinksInPath()].map { $0.path(percentEncoded: false) })
    }

    func advanceWorkspaceGeneration() -> UInt64 {
        let facades = sharedWorkspaceFacades
        for fac in facades {
            if let query = fac.windowState.workspaceSearchState.activeQuery,
               let rootAuth = fac.workspaceRootContext.workspaceSearchRootAuthority,
               fac.workspaceSearchAuthorityMatchesCurrentRoot(rootAuth), let rootURL = fac.workspaceRootURL
            {
                fac.windowState.workspaceSearchRefreshIntent = .init(
                    query: query, rootURL: rootURL, rootExpectation: rootAuth.directoryMutationExpectation
                )
            }
            fac.invalidateWorkspaceSearchForWorkspaceGenerationAdvance()
        }
        precondition(workspaceRootContext.workspaceGeneration < .max, "Workspace generation exhausted")
        workspaceRootContext.workspaceGeneration += 1
        for fac in facades where fac.windowState.workspaceSearchUI.pendingResumeGeneration != nil {
            fac.windowState.workspaceSearchUI.pendingResumeGeneration =
                fac.windowState.workspaceSearchUI.queryText.isEmpty ? nil : fac.workspaceRootContext.workspaceGeneration
        }
        return workspaceRootContext.workspaceGeneration
    }
}

/// Per-session state consolidated onto `AppDocumentRegistry`.
struct ManagedSessionRecord {
    var bindingID: EditorDocumentBindingID?; var writerInstallation: EditorDocumentBindingInstallation?
    var lifecycleGeneration: UInt64 = 0, externalDiskEventGeneration: UInt64 = 0
    var autosaveTask: SessionBackgroundTask?; var externalReloadTask: ExternalReloadTask?
    var externalDiskInspectionTask: ExternalDiskInspectionTask?
    var pendingExternalReloadApplication: PendingExternalReloadApplication?
    var cleanDetachedRecord: CleanDetachedSessionRecord?; var anchoredFileBinding: AnchoredWorkspaceSessionFileBinding?
    var unanchoredOwnershipProof: UnanchoredManagedSessionOwnershipProof?
    var imageAssetAuthority: RetainedEditorImageAssetDocumentAuthority?
    var indeterminateWrite: WorkspaceIndeterminateFileWrite?
    var indeterminateWriteContext: IndeterminateSessionWriteContext?
    var hasMutationWriteFence = false, isSaveAsPanelOpen = false, hasIndeterminateMutation = false
    var mutationRecoveryID: UUID?; var textRecoveryContext: WorkspaceMutationTextRecoveryContext?
    var textRecoveryTask: Task<Void, Never>?; var retainedAuthorityOwners: [RetiredWorkspaceAuthorityOwner] = []

    var isEmpty: Bool {
        bindingID == nil && writerInstallation == nil && lifecycleGeneration == 0 && externalDiskEventGeneration == 0
            && autosaveTask == nil && externalReloadTask == nil && externalDiskInspectionTask == nil
            && pendingExternalReloadApplication == nil && cleanDetachedRecord == nil && anchoredFileBinding == nil
            && unanchoredOwnershipProof == nil && imageAssetAuthority == nil && indeterminateWrite == nil
            && indeterminateWriteContext == nil && !hasMutationWriteFence && !isSaveAsPanelOpen
            && !hasIndeterminateMutation && mutationRecoveryID == nil && textRecoveryContext == nil
            && textRecoveryTask == nil && retainedAuthorityOwners.isEmpty
    }
}

/// Per-URL external-change & disk-metadata state consolidated onto `AppDocumentRegistry`.
struct ManagedURLRecord {
    var warmSession: DocumentSession?; var retiredSession: RetiredEditorDocumentSession?
    var lastKnownDiskHash: String?; var lastKnownDiskModificationDate: Date?
    var pendingExternalText: String?; var pendingExternalFileVersion: ObservedRetainedFileVersion?
    var deferredExternalResolution: DeferredExternalChangeResolution?
    var externalResolutionIntentCapture: ExternalResolutionIntentCapture?; var isDetached = false

    var isEmpty: Bool {
        warmSession == nil && retiredSession == nil && lastKnownDiskHash == nil && lastKnownDiskModificationDate == nil
            && pendingExternalText == nil && pendingExternalFileVersion == nil && deferredExternalResolution == nil
            && externalResolutionIntentCapture == nil && !isDetached
    }

    var hasExternalConflict: Bool {
        pendingExternalText != nil || pendingExternalFileVersion != nil
    }

    mutating func clearExternalState() {
        pendingExternalText = nil; pendingExternalFileVersion = nil; deferredExternalResolution = nil
        externalResolutionIntentCapture = nil; lastKnownDiskHash = nil; lastKnownDiskModificationDate = nil
        isDetached = false
    }
}

/// Consolidated per-session and per-URL O(1) state store owned by `AppDocumentRegistry`.
struct ManagedSessionTable {
    private(set) var sessions: [ObjectIdentifier: ManagedSessionRecord] = [:]
    private(set) var urls: [URL: ManagedURLRecord] = [:]

    subscript(session id: ObjectIdentifier) -> ManagedSessionRecord {
        get { sessions[id] ?? ManagedSessionRecord() }
        set { sessions[id] = newValue.isEmpty ? nil : newValue }
    }

    subscript(url key: URL) -> ManagedURLRecord {
        get { urls[key] ?? ManagedURLRecord() }
        set { urls[key] = newValue.isEmpty ? nil : newValue }
    }

    mutating func clearCleanDetachedRecords(forStateURL url: URL) {
        for (id, var record) in sessions where record.cleanDetachedRecord?.stateURL == url {
            record.cleanDetachedRecord = nil; self[session: id] = record
        }
    }

    mutating func cancelAllTasksAndStopRetiredOwners() {
        for record in sessions.values {
            record.externalReloadTask?.task.cancel(); record.externalDiskInspectionTask?.task.cancel()
            record.autosaveTask?.task.cancel(); record.textRecoveryTask?.cancel()
        }
        var stopped: Set<ObjectIdentifier> = []
        for record in urls.values {
            for owner in record.retiredSession?.securityScopedAuthorityOwners ?? []
                where stopped.insert(ObjectIdentifier(owner)).inserted
            {
                owner.stop()
            }
        }
    }
}
