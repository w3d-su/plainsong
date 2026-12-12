import Foundation
import MarkdownCore
import WorkspaceKit

/// The §5.2 "Same rule as Open" (`docs/window-state-gates.md`): WD1 focuses a window that
/// already shows the file, WD2 and §4.3 decide a root's context, and WD7 picks the window. An
/// empty target (no document and no root) takes the open; otherwise a new window does.
@MainActor
extension AppState {
    /// Opens `url` for a request this window received: File › Open…, Open Recent, the empty
    /// state, a preview link to a file outside this window's root, or New File's save panel.
    /// Finder, the Dock, and `open -a` arrive through `openExternalFile`, which first picks
    /// the frontmost workspace window by z-order and passes the scene SwiftUI made for the
    /// event: when the open needs a new window, that scene is it.
    func routeOpen(_ url: URL, eventScene: ExternalEventScene? = nil) {
        do {
            try validateWorkspaceMutationRecoveryStoresLoaded(at: url)
            // A shown document remains reachable even if its file disappeared.
            if let owner = windowShowingFile(at: url) {
                focusWindowShowingDocument(DocumentShownInAnotherWindow(
                    fileURL: url,
                    target: RegisteredWindowState(window: owner)
                ))
                return
            }
            let isDirectory = try SecurityScopedAccess.withAccess(to: url) {
                try Self.isDirectory(url)
            }
            if !isDirectory, FileKind(url: url) == nil {
                throw AppStateError.unsupportedFile(url)
            }
            guard !isEmptyWorkspaceWindow,
                  WorkspaceWindowRequests.shared.canOpenNewWindow(for: registry)
            else {
                // WD7: an empty window takes the open. Hosted fixtures have no scene for their
                // registry, so they keep opening here, as every window did before PR D2.
                try openInThisWindow(url)
                return
            }
            if isDirectory {
                // Refuse an overlapping root before a window appears for it (§4.3). When this
                // window is the only conflict (a folder inside its own root, or around its own
                // standalone file), no new window can take the folder, so it opens here,
                // replacing this window's workspace as Open did before PR D2.
                do {
                    try validateWorkspaceRootInstallation(
                        url: url,
                        sharing: matchingWorkspaceRoot(for: url),
                        installingWindow: nil
                    )
                } catch let conflict as WorkspaceRootOpenConflict where conflict.target.window === windowState {
                    try openInThisWindow(url)
                    return
                }
            }
            openInNewWindow(url, eventScene: eventScene)
        } catch {
            present(error, title: "Could Not Open File")
        }
    }

    /// WD7's new window: the event's own scene when `adopt` takes the open, otherwise a window
    /// requested from SwiftUI.
    private func openInNewWindow(_ url: URL, eventScene: ExternalEventScene?) {
        let open: (AppState) -> Void = { [weak self] facade in
            facade.performInRequestedWindow(origin: self, errorTitle: "Could Not Open File") {
                try facade.openInThisWindow(url)
            }
        }
        let reportLostWindow: () -> Void = { [weak self] in
            self?.present(AppStateError.newWindowDidNotOpen(url), title: "Could Not Open File")
        }
        if let eventScene,
           WorkspaceWindowRequests.shared.adopt(eventScene, then: open, ifItNeverOpens: reportLostWindow)
        {
            return
        }
        WorkspaceWindowRequests.shared.openNewWindow(on: registry, then: open, ifItNeverOpens: reportLostWindow)
    }

    /// Opens `url` in this window. A single file inside a root another window has open opens
    /// as a document of that root: this window attaches to the shared root context (WD2) and
    /// shows the file anchored there (§4.3, W6 bullet 8b).
    func openInThisWindow(_ url: URL) throws {
        let isDirectory = try SecurityScopedAccess.withAccess(to: url) {
            try Self.isDirectory(url)
        }
        guard !isDirectory, let (context, location) = openWorkspaceRoot(containing: url)
        else {
            try open(url: url, rememberAsLastOpened: true, preserveWorkspace: false)
            return
        }
        try refuseWindowFileOpenIfNeeded()
        let activation = try prepareAnchoredFileSessionActivation(at: location)
        try attachSharedWorkspace(context, url: location.rootAuthority.canonicalRootURL)
        commitAnchoredFileSessionActivation(activation)
        synchronizeWorkspaceTreeSelection(for: shownSession)
        rememberLastOpenedFile(url)
        rememberRecentItem(url)
    }

    /// Runs `open` in the new window a `routeOpen` or New File requested. If it fails there, the
    /// new window closes and the error appears in the window the request came from (for an
    /// external event, the frontmost window it started from), so no blank window is left
    /// behind (WD7).
    func performInRequestedWindow(origin: AppState?, errorTitle: String, _ open: () throws -> Void) {
        do {
            try open()
        } catch {
            let origin = origin.flatMap { origin in
                origin !== self && KeyWindowRouter.shared.hasAttachedWindow(origin) ? origin : nil
            }
            // With the requesting window gone, keep this window and show the error in it,
            // unless WD1 found the file in another window: then nothing needs this one.
            guard origin != nil || error is DocumentShownInAnotherWindow else {
                present(error, title: errorTitle)
                return
            }
            KeyWindowRouter.shared.closeAttachedWindow(of: self, skippingCloseChecks: true)
            // WD1's focus, or its fallback refusal, also runs from the requesting window.
            let reporter = origin ?? KeyWindowRouter.shared.home(for: registry) ?? self
            reporter.present(error, title: errorTitle)
        }
    }

    /// Resolve aliases of the parent before matching the root's literal spelling.
    /// Only the retained root authority can admit the file and supply its location.
    private func openWorkspaceRoot(
        containing url: URL
    ) -> (WorkspaceRootContext, WorkspaceFileSystemLocation)? {
        let roots = registry.activeWorkspaceRoots
        guard !roots.isEmpty else { return nil }
        let candidate = (try? WorkspaceFileSystemLocation(fileURL: url).fileURL) ?? url
        for context in roots where !context.facades.isEmpty {
            guard let authority = context.registrationAuthority,
                  let location = try? authority.canonicalizedLocation(forFileURL: candidate)
            else { continue }
            return (context, location)
        }
        return nil
    }
}
