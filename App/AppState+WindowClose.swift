import Foundation
import MarkdownCore
import WorkspaceKit

/// Closing a workspace window or tab (`docs/window-state-gates.md` §6.2, WD8 in
/// `docs/decisions/2026-10-29-windows-wd8-hybrid-blocked-close.md`).
///
/// `approveWindowClose` runs from `windowShouldClose`, while AppKit can still keep the window
/// open, and does everything that can fail: the preflight, saving the document, and releasing
/// the root. `finishWindowClose` runs from `willClose` and cannot fail.
@MainActor
extension AppState {
    /// Returns false, with the reason shown in this window, when the window must stay open.
    func approveWindowClose() -> Bool {
        guard WindowOpenAdmission.admits(windowState) else { return true }
        do {
            try preflightWindowClose()
            try flushShownDocumentBeforeClose()
            try releaseWorkspaceRootBeforeClose()
        } catch {
            presentCloseRefusal(error)
            return false
        }
        KeyWindowRouter.shared.noteCloseApproved(self)
        return true
    }

    /// §6.2 steps 3–5 for a window AppKit is closing. A close that skipped
    /// `windowShouldClose` (a blank window this app closes itself) still leaves its root here.
    func finishWindowClose() {
        if workspaceRootURL != nil, (try? closeWorkspaceForReplacement()) == nil {
            // Only a skip-check close reaches this with a root. Leave the root rather than
            // keep it attached to a window that is going away; its sessions stay warm with
            // their retained authority.
            detachSharedWorkspaceRoot()
        }
        // Step 5: this window's own work.
        teardownWorkspaceSearch()
        completionWorkspaceTask?.cancel()
        completionWorkspaceTask = nil
        cancelPendingEditorNavigationIfNeeded()
        notifyEditorFindWorkspaceDidClose()
        // The window leaves `.windowDocuments` first, so its document stops counting as
        // installed and no prompt the revoke below restores can land on this window. The
        // façade keeps no document: the app-owned façade reopens as an empty window.
        let previous = shownSession
        registry.unregister(windowState)
        shownSession = DocumentSession()
        observeCurrentDocument()
        notifyEditorFindDocumentDidSwitch()
        // Step 3: release this window's editor installations and its writer now, instead of
        // whenever SwiftUI dismantles the editor. A later dismantle finds nothing to revoke.
        for (installation, session) in editorBindingInstallations
            where editorInstallationWindows[installation]?.window === windowState
        {
            revokeEditorDocumentBinding(installation, session: session, expectedBindingID: installation.bindingID)
        }
        clearWindowPrompts()
        releaseUnreferencedSessionOwnership(for: previous)
        reconcileSessionPolicyAfterEditorLeaseChange()
        refreshWorkspaceMutationReconciliationPrompt()
        WindowPreviewControllers.invalidate(for: windowState)
    }

    /// The app-owned façade is shown again (Dock reopen, a file command, New Window): it rejoins
    /// every inventory as an empty window. Its blank owns nothing, so it takes no record.
    func reconnectReclaimedWindow() {
        clearWindowPrompts()
        // The closed owner was outside the registry's preferences fanout.
        reconcileLayoutModeAvailability()
        WindowOpenAdmission.set(windowState, admits: true)
        registry.register(windowState)
        refreshWorkspaceMutationReconciliationPrompt()
    }

    private func clearWindowPrompts() {
        externalChangePrompt = nil
        missingFilePrompt = nil
        indeterminateFileWriteReconciliationPrompt = nil
    }

    /// A refusal names the document that blocks it. When no window shows that document (the
    /// root release found it), Show opens it here so the user can resolve it.
    private func presentCloseRefusal(_ error: Error) {
        present(error, title: "Could Not Close Window")
        let blockingURL: URL? = switch error {
        case let AppStateError.unresolvedExternalChange(url), let AppStateError.missingFile(url):
            url
        case let MarkdownFileStoreError.writeRequiresReconciliation(url, _):
            url
        case let WorkspaceMutationError.indeterminateSession(url):
            url
        default:
            nil
        }
        guard let blockingURL, workspaceRootURL != nil,
              let blocking = registry.warmSession(at: blockingURL),
              !registry.isShownByAnyWindow(blocking)
        else {
            return
        }
        // A normal open needs a readable, reusable file. A missing or quarantined
        // document can only be shown from its retained session.
        presentedError?.showWindow = { [weak self, weak blocking, weak root = workspaceRootContext] in
            guard let self, let blocking, workspaceRootContext === root, workspaceRootURL != nil,
                  registry.isWarmSession(blocking, at: blockingURL),
                  !focusOtherWindowShowing(blocking)
            else { return }
            setCurrentDocument(blocking)
            handleSessionAccess(url: blockingURL, isDirty: blocking.isDirty)
        }
    }

    /// WD8: whether a dirty document that cannot be saved may close and stay warm. The registry
    /// must keep its text (a warm session or a text-recovery copy), its authority (a retained
    /// location), and the state its prompt is rebuilt from when a window shows it again (a
    /// change on disk or a recovery record). The LRU cannot drop it while it stays dirty,
    /// because eviction saves first and that save is refused.
    ///
    /// A missing file is not proof: ordinary opens read it first, and a standalone
    /// document has no root whose close refusal could bring it back.
    func hasCloseRetentionProof(for session: DocumentSession) -> Bool {
        let sessionIdentity = ObjectIdentifier(session)
        if workspaceMutationTextRecoveryContexts[sessionIdentity] != nil,
           registry.contains(session, in: [.textRecovery])
        {
            return true
        }
        guard let url = sessionStateURL(for: session),
              registry.isWarmSession(session, at: url),
              retainedManagedSessionLocation(for: session) != nil
        else {
            return false
        }
        return !detachedSessionURLs.contains(url)
            && (pendingExternalTexts[url] != nil || pendingExternalFileVersions[url] != nil)
    }

    /// Transient work and quarantine refuse the close; the user closes again once it settles.
    private func preflightWindowClose() throws {
        let session = shownSession
        let sessionIdentity = ObjectIdentifier(session)
        let url = sessionStateURL(for: session) ?? session.fileURL ?? workspaceRootURL
            ?? URL(fileURLWithPath: "Untitled")
        // Any of this window's editors, not only the shown one: the close revokes them all,
        // and revoking drops unsynchronized source.
        if hasPendingEditorSource(for: session) || pendingEditorSourceInstallations.keys.contains(where: {
            editorInstallationWindows[$0]?.window === windowState
        }) {
            throw AppStateError.pendingEditorSource(url)
        }
        if isSaving || externalReloadTasks[sessionIdentity] != nil
            || externalDiskInspectionTasks[sessionIdentity] != nil
            || pendingExternalReloadApplications[sessionIdentity] != nil
        {
            throw AppStateError.fileWorkInProgress(url)
        }
        if workspaceMutationNamespaceDepth > 0 {
            throw AppStateError.workspaceMutationInProgress(url)
        }
        if let insertion = registry.activeImageInsertions.values.first(where: { $0.window.window === windowState }) {
            throw AppStateError.workspaceMutationInProgress(insertion.rootURL)
        }
        if let write = indeterminateSessionWrites[sessionIdentity] {
            throw MarkdownFileStoreError.writeRequiresReconciliation(
                indeterminateSessionWriteContexts[sessionIdentity]?.location.fileURL ?? url,
                write
            )
        }
        if indeterminateWorkspaceMutationSessions.contains(sessionIdentity)
            || workspaceMutationWriteFences.contains(sessionIdentity)
        {
            throw WorkspaceMutationError.indeterminateSession(url)
        }
    }

    /// Step 2: a dirty document that can be saved is saved; a failed save keeps the window open.
    private func flushShownDocumentBeforeClose() throws {
        let session = shownSession
        guard session.isDirty else { return }
        if canAutosave(session: session) {
            try save(session: session)
            return
        }
        guard hasCloseRetentionProof(for: session) else {
            // A missing file stays in this window, where its banner offers Save Copy and Close.
            if let url = sessionStateURL(for: session), detachedSessionURLs.contains(url) {
                throw AppStateError.missingFile(url)
            }
            throw AppStateError.unsavedChangesPreventWindowClose(
                sessionStateURL(for: session) ?? session.fileURL ?? URL(fileURLWithPath: "Untitled")
            )
        }
    }

    /// Step 4: the last window on a root releases it (D1b); any other window leaves it and
    /// releases its own documents the root does not own (D1c). Either may refuse, so it runs
    /// before the close.
    private func releaseWorkspaceRootBeforeClose() throws {
        guard workspaceRootURL != nil else { return }
        try closeWorkspaceForReplacement()
    }
}
