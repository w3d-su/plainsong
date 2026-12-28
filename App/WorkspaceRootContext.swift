import EditorKit
import Foundation
import WorkspaceKit

/// Workspace-root state (`docs/window-state-gates.md` §3.2): scan snapshot, root authority,
/// generation, security scope, watcher, deferred refresh, image-placement fence, and thumbnails.
@MainActor
final class WorkspaceRootContext {
    var onExportHTMLContextChange: @MainActor (ExportHTMLStopReason, StaticString, UInt) -> Void = { _, fileID, line in
        UnwiredContainerHook.report("WorkspaceRootContext.onExportHTMLContextChange", fileID: fileID, line: line)
    }

    struct WindowReference { weak var facade: AppState? }

    var registrationAuthority: FSRootAuthority?; var windows: [WindowReference] = []
    var facades: [AppState] {
        windows.compactMap(\.facade).filter { $0.workspaceRootContext === self && $0.workspaceRootURL != nil }
    }

    func attach(_ facade: AppState) {
        windows.removeAll { $0.facade == nil || $0.facade === facade }; windows.append(.init(facade: facade))
    }

    func detach(_ facade: AppState) {
        windows.removeAll { $0.facade == nil || $0.facade === facade }
    }

    var workspaceSnapshot: WorkspaceFileSnapshot?; var workspaceSearchRootAuthority: FSRootAuthority?
    var workspaceInstalledCaptureGeneration: UInt64?; var workspaceGeneration: UInt64 = 0
    var workspaceReloadTask: Task<Void, Never>?
    var workspaceReloadPostProofHook: (@MainActor () throws -> Void)?
    var workspaceReloadPostLoadHook: (@MainActor () throws -> Void)?
    var workspaceReloadPostPrepareHook: (@MainActor () throws -> Void)?
    var workspaceAccess: SecurityScopedResourceAccess? {
        didSet { if oldValue !== workspaceAccess { noteExportHTMLContextChange(.workspaceChanged) } }
    }

    var workspaceWatcher: WorkspaceEventWatcher?
    var workspaceMutationRefreshPending = false, workspaceMutationExternalRefreshPending = false
    var workspaceMutationRefreshRootAuthority: FSRootAuthority?
    var workspaceImageAssetInsertionCount = 0
    var editorImageAssetDiscardEventHandler: EditorImageAssetDiscardEventHandler?
    let editorImageThumbnailRefreshProxy = EditorImageThumbnailRefreshProxy()

    deinit { workspaceReloadTask?.cancel(); workspaceWatcher?.stop() }

    func noteExportHTMLContextChange(
        _ reason: ExportHTMLStopReason,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) {
        onExportHTMLContextChange(reason, fileID, line)
    }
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
        for facade in facades {
            facade.retainActiveWorkspaceSearchRefreshIntent()
            facade.invalidateWorkspaceSearchForWorkspaceGenerationAdvance()
        }
        precondition(workspaceRootContext.workspaceGeneration < .max, "Workspace generation exhausted")
        workspaceRootContext.workspaceGeneration += 1
        for facade in facades {
            facade.rebindPendingWorkspaceSearchUIResumeAfterGenerationAdvance()
        }
        return workspaceRootContext.workspaceGeneration
    }

    func retainActiveWorkspaceSearchRefreshIntent() {
        guard let query = windowState.workspaceSearchState.activeQuery,
              let rootAuth = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceSearchAuthorityMatchesCurrentRoot(rootAuth), let rootURL = workspaceRootURL
        else { return }
        windowState.workspaceSearchRefreshIntent = .init(
            query: query, rootURL: rootURL, rootExpectation: rootAuth.directoryMutationExpectation
        )
    }
}
