import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

extension AppState {
    // swiftlint:disable:next function_body_length
    func openWorkspace(url: URL, rememberAsLastOpened: Bool) throws {
        try refuseWindowFileOpenIfNeeded()
        if let shared = matchingWorkspaceRoot(for: url) {
            if shared === workspaceRootContext, workspaceRootURL != nil {
                if shared.workspaceSnapshot == nil { installSharedWorkspaceTreeIfReady() }
                rememberWorkspaceIfNeeded(url, remember: rememberAsLastOpened)
                return
            }
            guard let rootAuthority = shared.registrationAuthority else {
                throw CocoaError(.fileNoSuchFile)
            }
            try validateWorkspaceRootInstallation(url: url, sharing: shared)
            try closeWorkspaceForReplacement()
            workspaceRootContext = shared
            connectWorkspaceRootContext()
            let root = rootAuthority.originalRootURL
            workspaceRootURL = root
            shared.attach(self)
            installSharedWorkspaceTreeIfReady()
            rememberWorkspaceIfNeeded(url, remember: rememberAsLastOpened)
            return
        }

        // Preflight before retiring the outgoing workspace or starting the new scope.
        try validateWorkspaceRootInstallation(url: url, sharing: nil)
        let access = registry.workspaceScopeStarter(url)
        let authority: WorkspaceFileSystemRootAuthority
        do {
            authority = try WorkspaceFileSystemRootAuthority(rootURL: url)
            try validateWorkspaceRootInstallation(url: authority.canonicalRootURL, sharing: nil)
            try closeWorkspaceForReplacement()
        } catch {
            access.stop()
            throw error
        }
        let context = workspaceRootContext
        context.registrationAuthority = authority
        registry.workspaceRoots[authority] = WorkspaceRootReference(context: context)
        workspaceRootContext.workspaceAccess = access
        workspaceRootURL = url
        context.attach(self)
        workspaceTree = WorkspaceFileTree(
            root: WorkspaceFileNode(
                id: "__workspace_root__",
                name: url.lastPathComponent,
                relativePath: "",
                kind: .directory,
                contentModificationDate: nil
            )
        )
        rememberWorkspaceIfNeeded(url, remember: rememberAsLastOpened)
        startSharedWorkspaceWatcher(root: url)
        scheduleWorkspaceReload(
            root: url,
            selectFirstIfNeeded: true,
            errorTitle: "Could Not Open Workspace"
        )
    }

    private func rememberWorkspaceIfNeeded(_ root: URL, remember: Bool) {
        guard remember else { return }
        rememberLastOpenedFile(root)
        rememberRecentItem(root)
    }

    /// Reads a file that will replace the workspace while the workspace is still open, so a file
    /// this window cannot load fails first and activation reuses the read. `nil` when a session
    /// that outlives the close (retired, or shown by another window) serves it from memory, or
    /// when the close may save this window's copy first.
    func prepareReplacementFileRead(url: URL) throws -> PreparedReplacementFileRead? {
        // Activation runs with no workspace installed, where `canonicalSessionURL` keeps `url`.
        let location = try WorkspaceFileSystemLocation(fileURL: url)
        let key = location.fileURL
        try refuseStatefulCollisionAfterWorkspaceReplacement(at: location)
        // Closing the workspace releases this window's own sessions. One that stays serves the
        // reopened file, unless it belongs to another folder: activation refuses that, so refuse
        // it here, before the close.
        if let warmSession = registry.warmSession(at: key), remainsWarmAfterWorkspaceReplacement(warmSession) {
            guard retainedManagedSessionLocation(for: warmSession) == location else {
                throw AppStateError.invalidSessionIdentity(key)
            }
            if isPreservedForAnotherWindow(warmSession) { return nil }
        }
        if retiredSessionMatch(for: key, matching: location) != nil {
            return nil
        }
        let read = try prepareEditorImageAssetDocumentRead(fileStore: registry.fileStore, at: location)
        var identity = read.result.metadata.identity
        // A resign-key flush may already have retried a failed teardown save.
        for retiredURL in retirementURLs(ofFileAt: location, identity: identity)
            where registry.table[url: retiredURL].retiredSession?.session.isDirty == false
        {
            finishRetiredEditorDocumentSessionIfPossible(retiredURL)
        }
        // Closing the workspace saves this window's dirty copy of the file, so activation reads
        // the saved file instead. A copy whose editor is still live is saved only when the editor
        // lets go. Opened through another folder, the new session would own the file by then and
        // that save would be refused.
        let unsaved = unsavedSessions(ofFileAt: location, identity: identity)
        for session in unsaved {
            try save(session: session)
            finishRetiredEditorDocumentSessionIfPossible(for: session)
        }
        // A save replaces the file. Another spelling of its name now reaches the new file, but a
        // hard link still reaches the old one, which the saved session no longer owns.
        if !unsaved.isEmpty, case let .regular(current) = WorkspaceNoFollowFileInspector.status(at: location) {
            identity = current
        }
        // Activation cannot reuse a remaining retirement through the new parent authority.
        guard retirementURLs(ofFileAt: location, identity: identity).isEmpty else {
            throw AppStateError.invalidSessionIdentity(key)
        }
        if !unsaved.isEmpty { return nil }
        let shownURL = sessionStateURL(for: shownSession)
        if registry.warmSession(at: key) != nil
            || shownURL.map({ exactFileURLSpellingMatches($0, key) }) == true
        {
            return nil
        }
        return PreparedReplacementFileRead(location: location, read: read)
    }

    /// Runs activation's authority check before the close.
    private func refuseStatefulCollisionAfterWorkspaceReplacement(at location: WorkspaceFileSystemLocation) throws {
        let key = location.fileURL
        // A recovery of this window's own folder refuses the close itself, with its own message.
        guard nextWorkspaceMutationRecoveryBlockingClosure() == nil,
              hasStatefulRetainedAuthorityCollision(
                  at: key,
                  candidateLocation: location,
                  retaining: retainsStateAfterWorkspaceReplacement
              )
        else { return }
        let record = registry.table[url: key]
        if record.pendingExternalText != nil || record.pendingExternalFileVersion != nil {
            throw AppStateError.unresolvedExternalChange(key)
        }
        throw AppStateError.invalidSessionIdentity(key)
    }

    private func retainsStateAfterWorkspaceReplacement(_ session: DocumentSession) -> Bool {
        // Root release keeps the shown document until activation and retires live editors.
        // Existing retirements and recoveries keep their state even without an installation.
        registry.contains(session, in: [.fileBackedWindowDocuments, .editorInstallations, .retired, .mutationRecovery])
            || remainsWarmAfterWorkspaceReplacement(session)
    }

    // swiftlint:disable:next function_body_length
    func activateFileSession(
        url: URL,
        preparedRead replacementRead: PreparedReplacementFileRead? = nil
    ) throws {
        let requestedURL = try canonicalSessionURL(for: url)
        // The candidate location is only a cache discriminator. A cached or retired session
        // must match it through its existing retained authority; its new authority/metadata is
        // never adopted from this capture before external-change arbitration.
        let location = try WorkspaceFileSystemLocation(fileURL: requestedURL)
        let key = location.fileURL
        // URL-keyed prompt/detachment state is only safe while it belongs to the same retained
        // authority. Do not let a replacement parent B install at A's lexical spelling and
        // inherit, clear, or overwrite a still-stateful retired/current A session.
        guard !hasStatefulRetainedAuthorityCollision(
            at: key,
            candidateLocation: location
        ) else {
            throw AppStateError.invalidSessionIdentity(key)
        }
        if let cachedSession = registry.warmSession(at: key) {
            guard retainedManagedSessionLocation(for: cachedSession) == location else {
                throw AppStateError.invalidSessionIdentity(key)
            }
            guard let cachedURL = sessionStateURL(for: cachedSession),
                  exactFileURLSpellingMatches(cachedURL, key)
            else {
                throw AppStateError.invalidSessionIdentity(key)
            }
            if cachedSession === shownSession {
                synchronizeWorkspaceTreeSelection(for: cachedSession)
                handleSessionAccess(url: key, isDirty: cachedSession.isDirty)
                return
            }
            moveCurrentDocumentWorkToBackgroundBeforeSwitch()
            setCurrentDocument(cachedSession)
            handleExternalChange(for: cachedSession, advancingDiskEvent: false)
            handleSessionAccess(url: key, isDirty: cachedSession.isDirty)
            return
        }

        if let retiredSession = recoverRetiredSession(
            for: key,
            matching: location
        ) {
            activateRetiredFileSession(retiredSession, canonicalURL: key)
            return
        }

        let loadLocation = if let installedAuthority = workspaceRootContext.workspaceSearchRootAuthority,
                              workspaceRootContext.workspaceInstalledCaptureGeneration
                              == workspaceRootContext.workspaceGeneration,
                              let installedLocation = try? installedAuthority.canonicalizedLocation(
                                  forFileURL: requestedURL
                              )
        {
            installedLocation
        } else {
            location
        }
        let preparedRead = if let replacementRead, replacementRead.location == loadLocation {
            replacementRead.read
        } else {
            try prepareEditorImageAssetDocumentRead(
                fileStore: registry.fileStore,
                at: loadLocation
            )
        }
        let loaded = preparedRead.result
        let file = loaded.file
        let session = DocumentSession(
            opening: file.text,
            url: file.url,
            fileKind: file.fileKind
        )
        moveCurrentDocumentWorkToBackgroundBeforeSwitch()
        retainUnanchoredManagedSessionOwnership(
            for: session,
            location: loadLocation,
            identity: loaded.metadata.identity,
            sha256Digest: loaded.sha256Digest,
            preparedImageAssetAuthority: preparedRead.preparedAuthority
        )
        registry.setWarmSession(session, at: key)
        registry.setDetached(false, for: key)
        if let prompt = windowState.missingFilePrompt,
           exactFileURLSpellingMatches(prompt.fileURL, key)
        {
            windowState.missingFilePrompt = nil
        }
        recordKnownDiskText(file.text, for: key)
        setCurrentDocument(session)
        handleSessionAccess(url: key, isDirty: session.isDirty)
    }

    func setCurrentDocument(
        _ session: DocumentSession,
        synchronizingWorkspaceTree: Bool = true,
        requestingEditorFocus: Bool = WorkspaceSelectionFocus.requestsEditorFocus
    ) {
        guard shownSession !== session else { return }
        let previousSession = shownSession
        moveCurrentDocumentWorkToBackgroundBeforeSwitch()
        if requestingEditorFocus {
            requestEditorFocus()
        }
        if synchronizingWorkspaceTree {
            synchronizeWorkspaceTreeSelection(for: session)
        }
        cancelPendingEditorNavigationIfNeeded()
        transferEditorWriterForAdoption(of: session)
        shownSession = session
        releaseUnreferencedSessionOwnership(for: previousSession)
        refreshWorkspaceWatcherEventFilter()
        clearPromptsNotMatchingCurrentDocument()
        restoreRecoveryPrompt(for: session)
        if registry.table[session: ObjectIdentifier(session)].indeterminateWrite != nil {
            refreshIndeterminateFileWriteReconciliation(for: session)
        }
        observeCurrentDocument()
        scheduleCompletionWorkspaceRefresh()
        notifyEditorFindDocumentDidSwitch()
    }

    func handleSessionAccess(url: URL, isDirty: Bool) {
        let evictions = registry.sessionPolicy.access(
            url,
            isDirty: isDirty,
            protectedURLs: protectedSessionURLs(),
            installedURLs: installedSessionURLs()
        )
        handleSessionEvictions(evictions)
    }

    private func activateRetiredFileSession(
        _ session: DocumentSession,
        canonicalURL: URL
    ) {
        _ = advanceSessionLifecycle(for: session)
        if session !== shownSession {
            moveCurrentDocumentWorkToBackgroundBeforeSwitch()
            registry.setWarmSession(session, at: canonicalURL)
            setCurrentDocument(session)
        } else {
            registry.setWarmSession(session, at: canonicalURL)
            synchronizeWorkspaceTreeSelection(for: session)
        }
        handleExternalChange(for: session, advancingDiskEvent: false)
        restoreRecoveryPrompt(for: session)
        handleSessionAccess(url: canonicalURL, isDirty: session.isDirty)
    }

    func rememberLastOpenedFile(_ url: URL) {
        do {
            try registry.lastOpenedFileStore.save(url)
        } catch {
            present(error, title: "Could Not Remember Last File")
        }
    }

    func rememberRecentItem(_ url: URL) {
        do {
            try registry.recentItemStore.save(url)
            registry.recentItemURLs = try registry.recentItemStore.restore()
        } catch {
            registry.recentItemURLs = (try? registry.recentItemStore.restore()) ?? registry.recentItemURLs
        }
    }
}

struct PreparedReplacementFileRead {
    let location: WorkspaceFileSystemLocation
    let read: PreparedEditorImageAssetDocumentRead
}
