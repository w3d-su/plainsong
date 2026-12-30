import EditorKit
import Foundation
import WorkspaceKit

/// Workspace-root state (`docs/window-state-gates.md` §3.2).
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
        didSet { if oldValue !== workspaceAccess { onExportHTMLContextChange(.workspaceChanged, #fileID, #line) } }
    }

    var workspaceWatcher: WorkspaceEventWatcher?
    var workspaceMutationRefreshPending = false, workspaceMutationExternalRefreshPending = false
    var workspaceMutationRefreshRootAuthority: FSRootAuthority?
    var workspaceImageAssetInsertionCount = 0
    var editorImageAssetDiscardEventHandler: EditorImageAssetDiscardEventHandler?
    let editorImageThumbnailRefreshProxy = EditorImageThumbnailRefreshProxy()

    deinit { workspaceReloadTask?.cancel(); workspaceWatcher?.stop() }
}
