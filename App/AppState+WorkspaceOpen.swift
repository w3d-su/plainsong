import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

struct PreparedReplacementFileRead { let location: FSLocation, read: PreparedEditorImageAssetDocumentRead }

extension AppState {
    func openWorkspace(url: URL, rememberAsLastOpened: Bool) throws {
        try refuseWindowFileOpenIfNeeded()
        if let shared = matchingWorkspaceRoot(for: url) {
            if shared === workspaceRootContext, workspaceRootURL != nil {
                rememberWorkspaceIfNeeded(url, remember: rememberAsLastOpened); return
            }
            guard let rootAuth = shared.registrationAuthority else { throw CocoaError(.fileNoSuchFile) }
            try validateWorkspaceRootInstallation(url: url, sharing: shared)
            try closeWorkspaceForReplacement()
            workspaceRootContext = shared; connectWorkspaceRootContext()
            workspaceRootURL = rootAuth.originalRootURL; shared.attach(self)
            installSharedWorkspaceTreeIfReady(); rememberWorkspaceIfNeeded(url, remember: rememberAsLastOpened); return
        }
        try validateWorkspaceRootInstallation(url: url, sharing: nil)
        let access = registry.workspaceScopeStarter(url); let authority: FSRootAuthority
        do {
            authority = try FSRootAuthority(rootURL: url)
            try validateWorkspaceRootInstallation(url: authority.canonicalRootURL, sharing: nil)
            try closeWorkspaceForReplacement()
        } catch { access.stop(); throw error }
        let ctx = workspaceRootContext; ctx.registrationAuthority = authority
        registry.workspaceRoots[authority] = .init(context: ctx)
        ctx.workspaceAccess = access; workspaceRootURL = url; ctx.attach(self)
        workspaceTree = WorkspaceFileTree(root: WorkspaceFileNode(
            id: "__workspace_root__", name: url.lastPathComponent, relativePath: "",
            kind: .directory, contentModificationDate: nil
        ))
        rememberWorkspaceIfNeeded(url, remember: rememberAsLastOpened)
        startSharedWorkspaceWatcher(root: url)
        scheduleWorkspaceReload(root: url, selectFirstIfNeeded: true, errorTitle: "Could Not Open Workspace")
    }

    private func rememberWorkspaceIfNeeded(_ root: URL, remember: Bool) {
        guard remember else { return }
        rememberLastOpenedFile(root); rememberRecentItem(root)
    }

    func prepareReplacementFileRead(url: URL) throws -> PreparedReplacementFileRead? {
        let loc = try FSLocation(fileURL: url), key = loc.fileURL
        if let warm = registry.warmSession(at: key), retainedManagedSessionLocation(for: warm) == loc,
           isPreservedForAnotherWindow(warm) { return nil }
        if retiredSessionMatch(for: key, matching: loc) != nil { return nil }
        let read = try prepareEditorImageAssetDocumentRead(fileStore: registry.fileStore, at: loc)
        if registry.warmSession(at: key) != nil || sessionStateURL(for: shownSession)?.matchesPath(key) == true {
            return nil
        }
        return .init(location: loc, read: read)
    }

    func activateFileSession(url: URL, preparedRead replacementRead: PreparedReplacementFileRead? = nil) throws {
        let requestedURL: URL
        if let workspaceRootURL {
            requestedURL = url.standardizedFileURL.resolvingSymlinksInPath()
            _ = try WorkspaceRootContainment.relativePath(for: requestedURL, rootURL: workspaceRootURL)
        } else { requestedURL = url }
        let loc = try FSLocation(fileURL: requestedURL), key = loc.fileURL
        guard !hasStatefulRetainedAuthorityCollision(at: key, candidateLocation: loc) else {
            throw AppStateError.invalidSessionIdentity(key)
        }
        if let cached = registry.warmSession(at: key) {
            guard retainedManagedSessionLocation(for: cached) == loc,
                  sessionStateURL(for: cached)?.matchesPath(key) == true
            else { throw AppStateError.invalidSessionIdentity(key) }
            activateWarmOrRetiredSession(cached, canonicalURL: key, isRetired: false); return
        }
        if let match = retiredSessionMatch(for: key, matching: loc) {
            if match.1.awaitingInstallations.isEmpty {
                registry[match.0].retiredSession = nil
                for owner in match.1.securityScopedAuthorityOwners {
                    owner.release(match.1.session)
                }
            }
            activateWarmOrRetiredSession(match.1.session, canonicalURL: key, isRetired: true); return
        }
        try loadAndActivateFreshFileSession(
            requestedURL: requestedURL, location: loc, key: key, replacementRead: replacementRead
        )
    }

    private func activateWarmOrRetiredSession(_ session: DocumentSession, canonicalURL key: URL, isRetired: Bool) {
        if isRetired { _ = advanceSessionLifecycle(for: session) }
        if session === shownSession {
            if isRetired { registry.setWarmSession(session, at: key) }
            synchronizeWorkspaceTreeSelection(for: session)
            if isRetired {
                handleExternalChange(for: session, advancingDiskEvent: false)
                restoreRecoveryPrompt(for: session)
            }
        } else {
            moveCurrentDocumentWorkToBackgroundBeforeSwitch()
            if isRetired { registry.setWarmSession(session, at: key) }
            setCurrentDocument(session)
            handleExternalChange(for: session, advancingDiskEvent: false)
            if isRetired { restoreRecoveryPrompt(for: session) }
        }
        handleSessionAccess(url: key, isDirty: session.isDirty)
    }

    private func loadAndActivateFreshFileSession(
        requestedURL: URL, location: FSLocation, key: URL, replacementRead: PreparedReplacementFileRead?
    ) throws {
        let loadLoc: FSLocation =
            if let auth = workspaceRootContext.workspaceSearchRootAuthority,
            workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration,
            let installed = try? auth.canonicalizedLocation(forFileURL: requestedURL)
            { installed } else { location }
        let read = try (replacementRead?.location == loadLoc ? replacementRead?.read : nil)
            ?? prepareEditorImageAssetDocumentRead(fileStore: registry.fileStore, at: loadLoc)
        let file = read.result.file
        let session = DocumentSession(opening: file.text, url: file.url, fileKind: file.fileKind)
        moveCurrentDocumentWorkToBackgroundBeforeSwitch()
        retainUnanchoredManagedSessionOwnership(
            for: session, location: loadLoc, identity: read.result.metadata.identity,
            sha256Digest: read.result.sha256Digest, preparedImageAssetAuthority: read.preparedAuthority
        )
        registry.setWarmSession(session, at: key); registry.setDetached(false, for: key)
        if windowState.missingFilePrompt?.fileURL.matchesPath(key) == true { windowState.missingFilePrompt = nil }
        recordKnownDiskText(file.text, for: key); setCurrentDocument(session)
        handleSessionAccess(url: key, isDirty: session.isDirty)
    }

    func setCurrentDocument(
        _ session: DocumentSession, synchronizingWorkspaceTree: Bool = true,
        requestingEditorFocus: Bool = WorkspaceSelectionFocus.requestsEditorFocus
    ) {
        guard shownSession !== session else { return }
        let previous = shownSession; moveCurrentDocumentWorkToBackgroundBeforeSwitch()
        if requestingEditorFocus { requestEditorFocus() }
        if synchronizingWorkspaceTree { synchronizeWorkspaceTreeSelection(for: session) }
        cancelPendingEditorNavigationIfNeeded(); transferEditorWriterForAdoption(of: session)
        shownSession = session; releaseUnreferencedSessionOwnership(for: previous)
        refreshWorkspaceWatcherEventFilter(); clearPromptsNotMatchingCurrentDocument()
        restoreRecoveryPrompt(for: session)
        if registry[session].indeterminateWrite != nil { refreshIndeterminateFileWriteReconciliation(for: session) }
        observeCurrentDocument(); scheduleCompletionWorkspaceRefresh(); notifyEditorFindDocumentDidSwitch()
    }

    func handleSessionAccess(url: URL, isDirty: Bool) {
        handleSessionEvictions(registry.sessionPolicy.access(
            url, isDirty: isDirty, protectedURLs: protectedSessionURLs(), installedURLs: installedSessionURLs()
        ))
    }

    func rememberLastOpenedFile(_ url: URL) {
        presentError(title: "Could Not Remember Last File") { try registry.lastOpenedFileStore.save(url) }
    }

    func rememberRecentItem(_ url: URL) {
        do {
            try registry.recentItemStore.save(url)
            registry.recentItemURLs = try registry.recentItemStore.restore()
        } catch { registry.recentItemURLs = (try? registry.recentItemStore.restore()) ?? registry.recentItemURLs }
    }
}
