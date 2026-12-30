import Foundation
import WorkspaceKit

private final class WorkspaceEventWatcherBox: @unchecked Sendable { weak var watcher: WorkspaceEventWatcher? }

@MainActor extension AppState {
    func startSharedWorkspaceWatcher(for url: URL, context ctx: WorkspaceRootContext) {
        let box = WorkspaceEventWatcherBox()
        let watcher = WorkspaceEventWatcher(rootURL: url) { [weak ctx, box, url] in
            Task { @MainActor [weak ctx] in
                guard let ctx, let fac = ctx.facades.first else { return }; let watcher = box.watcher
                let drop: String? = watcher !== ctx.workspaceWatcher ? "replaced"
                    : (watcher == nil || watcher?.isStopped == true) ? "stopped"
                    : fac.workspaceRootURL?.matchesPath(url) != true ? "rootChanged" : nil
                let hopLine: UInt = #line
                fac.traceWorkspaceWatcherDelivery(dropReason: drop, watcher: watcher, fileID: #fileID, line: hopLine)
                if drop == nil { fac.refreshWorkspaceAfterFileSystemChange(fileID: #fileID, line: hopLine) }
            }
        }
        box.watcher = watcher; ctx.workspaceWatcher = watcher; watcher.start()
    }
}
