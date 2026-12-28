import AppKit
import Combine
import EditorKit
import MarkdownCore
import WorkspaceKit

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
            if oldValue !== currentDocument { noteExportHTMLContextChange(.documentChanged) }
        }
    }

    @Published var layoutMode: EditorLayoutMode
    @Published var workspaceRootURL: URL? {
        didSet { if oldValue != workspaceRootURL { noteExportHTMLContextChange(.workspaceChanged) } }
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
            ExportHTMLStatusBanner.announce(
                exportHTMLStatus, previous: oldValue, post: exportHTMLOperations.announcementPoster
            )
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

    func clearFilePrompts(matching targetURL: URL) {
        clearFilePrompts { $0.matchesPath(targetURL) }
    }

    func clearAllFilePrompts() {
        externalChangePrompt = nil; missingFilePrompt = nil
    }

    func relocateFilePrompts(from oldURL: URL, to newURL: URL) {
        if externalChangePrompt?.fileURL.matchesPath(oldURL) == true { externalChangePrompt = .init(fileURL: newURL) }
        if missingFilePrompt?.fileURL.matchesPath(oldURL) == true { missingFilePrompt = .init(fileURL: newURL) }
    }

    func noteEditorReplaceAuthorityInputDidChange(fileID: StaticString = #fileID, line: UInt = #line) {
        onEditorReplaceAuthorityInputChange(fileID, line)
    }

    func noteExportHTMLContextChange(
        _ reason: ExportHTMLStopReason,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) {
        onExportHTMLContextChange(reason, fileID, line)
    }
}

@MainActor
final class EditorNavigationChannelState {
    var generation: UInt64 = 0; var lastWorkspaceSearchNavigationID: UInt64?
    #if DEBUG
        var writeHistory: [String] = []
    #endif
}
