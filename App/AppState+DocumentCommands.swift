import AppKit
import Foundation
import MarkdownCore
import UniformTypeIdentifiers
import WorkspaceKit

/// File › Open…, Save, launch restoration, and error presentation.
extension AppState {
    func restoreLastOpenedFileIfNeeded() {
        // A refused extra scene must not consume the one app-global restore attempt, and a
        // window opened after launch (New Window, a WD7 open) never restores (§6.1).
        guard WindowOpenAdmission.admits(windowState), KeyWindowRouter.shared.isHome(self) else { return }
        guard !didAttemptRestore else { return }
        didAttemptRestore = true

        restoreWorkspaceMutationOperationRecoveryIfNeeded()
        restoreWorkspaceMutationTextRecoveryIfNeeded()

        if let recoveryLoadError = workspaceMutationRecoveryLoadErrors.first {
            present(recoveryLoadError, title: "Could Not Load Workspace Recovery")
            return
        }
        guard workspaceMutationRecoveries.isEmpty,
              pendingWorkspaceMutationOperationRecoveryRecords.isEmpty,
              pendingWorkspaceMutationTextRecoveryRecords.isEmpty,
              workspaceMutationTextRecoveryContexts.isEmpty
        else {
            return
        }
        guard shouldRestoreLastOpenedFile, workspaceRootURL == nil, shownSession.fileURL == nil else {
            return
        }
        do {
            if let url = try lastOpenedFileStore.restore() {
                try open(url: url, rememberAsLastOpened: false, preserveWorkspace: false)
            }
        } catch {
            present(error, title: "Could Not Reopen Last File")
        }
    }

    func openFile() {
        do {
            try refuseWindowFileOpenIfNeeded()
            try validateWorkspaceMutationRecoveryStoresLoaded()
        } catch {
            present(error, title: "Could Not Open File")
            return
        }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        // `.folder` must be included: setting `allowedContentTypes` otherwise disables
        // directory selection in the panel even when `canChooseDirectories` is true,
        // so folder workspaces could not be chosen despite the message inviting it.
        panel.allowedContentTypes = Self.supportedContentTypes + [.folder]
        panel.directoryURL = preferences.defaultFolderURL
        panel.message = "Choose a Markdown or MDX file, or a folder workspace."

        guard panel.runModal() == .OK, let url = panel.url else { return }

        routeOpen(url)
    }

    /// Finder Open With, a Dock drop, `open -a`, and `onOpenURL` (§5.2): the frontmost
    /// workspace window by AppKit z-order receives the request, even before activation.
    /// `eventScene` is the scene SwiftUI made for the event (`WindowFacadeHolder.openExternalURL`):
    /// it becomes the open's new window (WD7), or closes as it attaches when another window
    /// takes the open.
    func openExternalFile(_ url: URL, from eventScene: ExternalEventScene? = nil) {
        let target = KeyWindowRouter.shared.facadeForExternalOpen(fallback: self)
        guard target !== self else {
            // No other workspace window (launch, or an open with every window closed): the
            // event's scene takes the open itself.
            routeOpen(url)
            return
        }
        guard let eventScene else {
            target.openExternalFile(url)
            return
        }
        // Marked before routing; adopting the scene as the open's new window clears the mark.
        WorkspaceWindowRequests.shared.closeWhenAttached(eventScene)
        target.routeOpen(url, eventScene: eventScene)
    }

    func save() {
        do {
            try saveCurrentDocument()
        } catch {
            present(error, title: "Could Not Save File")
        }
    }

    func dismissError() {
        presentedError = nil
    }

    func present(_ error: Error, title: String) {
        if let shown = error as? DocumentShownInAnotherWindow {
            // WD1: an open that names a file another window shows focuses that window.
            focusWindowShowingDocument(shown)
            return
        }
        let showWindow: (@MainActor () -> Void)? = if let conflict = error as? WorkspaceRootOpenConflict {
            {
                if let window = conflict.target.window {
                    KeyWindowRouter.shared.focus(window)
                }
            }
        } else {
            nil
        }
        presentedError = UserVisibleError(
            title: title,
            message: userVisibleDescription(for: error),
            showWindow: showWindow
        )
    }

    /// Session failures land on the window showing `session`. An unseen warm session uses
    /// the home window (`docs/window-state-gates.md` §3.2, W3 bullets 5–6).
    ///
    /// Only a refusal the user caused (Quit) passes `activatesWindow`. A background failure,
    /// such as autosave, leaves the key window alone: making another window key would send
    /// the user's next keystroke into a different document.
    func present(
        _ error: Error,
        title: String,
        for session: DocumentSession,
        activatesWindow: Bool = false
    ) {
        let visible = UserVisibleError(
            title: title,
            message: userVisibleDescription(for: error)
        )
        let matching = registry.connectedWindows.filter { $0.shownSession === session }
        if let shown = matching.first(where: { KeyWindowRouter.shared.hasAttachedWindow($0) }) {
            shown.presentedError = visible
            if activatesWindow {
                KeyWindowRouter.shared.focus(shown)
            }
            return
        }
        if activatesWindow, WorkspaceSceneReopener.shared.reopenShowing(visible) {
            return
        }
        let window = matching.first ?? (KeyWindowRouter.shared.home(for: registry) ?? self).windowState
        window.presentedError = visible
        if activatesWindow {
            KeyWindowRouter.shared.focus(window)
        }
    }

    /// Termination refusals with no session. A visible home window comes forward. With no
    /// window, the workspace scene opens again and then shows the error.
    func presentOnHome(_ error: Error, title: String) {
        let visible = UserVisibleError(
            title: title,
            message: userVisibleDescription(for: error)
        )
        if let home = KeyWindowRouter.shared.home(for: registry),
           KeyWindowRouter.shared.hasAttachedWindow(home)
        {
            home.presentedError = visible
            KeyWindowRouter.shared.focus(home.windowState)
            return
        }
        if WorkspaceSceneReopener.shared.reopenShowing(visible) {
            return
        }
        present(error, title: title)
        KeyWindowRouter.shared.focus(windowState)
    }

    func refuseWindowFileOpenIfNeeded() throws {
        guard WindowOpenAdmission.admits(windowState) else {
            throw AppStateError.windowFileOpenRefused
        }
    }

    private func userVisibleDescription(for error: Error) -> String {
        guard case let MarkdownFileStoreError.writeRequiresReconciliation(url, result) = error
        else {
            return error.localizedDescription
        }

        let reconciliation =
            "\(url.lastPathComponent) may already contain the new bytes and must be reconciled."
        return switch result.recoveryArtifact {
        case .none:
            reconciliation
        case let .retained(location):
            "\(reconciliation) A recovery artifact was retained at \(location.fileURL.path)."
        case let .removalIndeterminate(location):
            "\(reconciliation) Removal of the recovery artifact at \(location.fileURL.path) could not be confirmed."
        }
    }
}

extension AppState {
    static var supportedContentTypes: [UTType] {
        [
            UTType(filenameExtension: "md"),
            UTType(filenameExtension: "markdown"),
            UTType(filenameExtension: "mdx"),
        ].compactMap { $0 }
    }
}

/// Document facts the menus, toolbar, and preview read.
extension AppState {
    var hasOpenDocument: Bool {
        shownSession.fileURL != nil
    }

    var canSave: Bool {
        guard let url = sessionStateURL(for: shownSession) else {
            return false
        }
        return !hasWorkspaceMutationRecoveryLoadFailure &&
            !isSaving &&
            !hasPendingEditorSource(for: shownSession) &&
            externalReloadTasks[ObjectIdentifier(shownSession)] == nil &&
            indeterminateSessionWrites[ObjectIdentifier(shownSession)] == nil &&
            !workspaceMutationWriteFences.contains(ObjectIdentifier(shownSession)) &&
            !indeterminateWorkspaceMutationSessions.contains(ObjectIdentifier(shownSession)) &&
            !detachedSessionURLs.contains(url) &&
            pendingExternalTexts[url] == nil &&
            pendingExternalFileVersions[url] == nil &&
            !isSaveBlockedByWindowPrompt(at: url)
    }

    var windowTitle: String {
        workspaceRootURL?.lastPathComponent ?? shownSession.fileURL?.lastPathComponent ?? "Plainsong"
    }

    var previewAssetRootURL: URL? {
        workspaceRootURL
    }
}
