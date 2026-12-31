import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

private struct EditorDocumentRetirementPlan {
    let canonicalURL: URL, session: DocumentSession
    let installations: Set<EditorBindInst>, requiresWorkspaceAuthority: Bool
}

@MainActor extension AppState {
    func openWorkspace(url: URL, rememberAsLastOpened: Bool) throws {
        try refuseWindowFileOpenIfNeeded()
        let shared = registry.activeWorkspaceRoots.first { ctx in
            guard !ctx.facades.isEmpty, let auth = ctx.registrationAuthority else { return false }
            return (try? auth.proveSelectedSpellingNamesCapturedIdentity(selectedRootURL: url)) != nil
        }
        if let shared {
            if shared === workspaceRootContext, workspaceRootURL != nil {
                if rememberAsLastOpened { rememberLastOpenedFile(url); rememberRecentItem(url) }; return
            }
            guard let rootAuth = shared.registrationAuthority else { throw CocoaError(.fileNoSuchFile) }
            try validateWorkspaceRootInstallation(url: url, sharing: shared); try closeWorkspaceForReplacement()
            workspaceRootContext = shared; connectWorkspaceRootContext()
            workspaceRootURL = rootAuth.originalRootURL; shared.attach(self); installSharedWorkspaceTreeIfReady()
            if rememberAsLastOpened { rememberLastOpenedFile(url); rememberRecentItem(url) }; return
        }
        try validateWorkspaceRootInstallation(url: url, sharing: nil)
        let access = registry.workspaceScopeStarter(url); let authority: FSRootAuthority
        do {
            authority = try FSRootAuthority(rootURL: url)
            try validateWorkspaceRootInstallation(url: authority.canonicalRootURL, sharing: nil)
            try closeWorkspaceForReplacement()
        } catch { access.stop(); throw error }
        let ctx = workspaceRootContext; ctx.registrationAuthority = authority
        registry.workspaceRoots[authority] = .init(context: ctx); ctx.workspaceAccess = access
        workspaceRootURL = url; ctx.attach(self)
        workspaceTree = WorkspaceFileTree(root: WorkspaceFileNode(id: "__workspace_root__",
                                                                  name: url.lastPathComponent, relativePath: "",
                                                                  kind: .directory, contentModificationDate: nil))
        if rememberAsLastOpened { rememberLastOpenedFile(url); rememberRecentItem(url) }
        startSharedWorkspaceWatcher(for: url, context: ctx)
        scheduleWorkspaceReload(root: url, selectFirstIfNeeded: true, errorTitle: "Could Not Open Workspace")
    }

    func activateFileSession(
        url: URL,
        preparedRead replacementRead: (location: FSLocation, read: PreparedEditorImageAssetDocumentRead)? = nil
    ) throws {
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
                match.1.securityScopedAuthorityOwners.forEach { $0.release(match.1.session) }
            }
            activateWarmOrRetiredSession(match.1.session, canonicalURL: key, isRetired: true); return
        }
        let loadLoc: FSLocation =
            if let auth = workspaceRootContext.workspaceSearchRootAuthority,
            workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration,
            let installed = try? auth.canonicalizedLocation(forFileURL: requestedURL) { installed } else { loc }
        let read = try (replacementRead?.location == loadLoc ? replacementRead?.read : nil)
            ?? prepareEditorImageAssetDocumentRead(fileStore: registry.fileStore, at: loadLoc)
        let file = read.result.file
        let session = DocumentSession(opening: file.text, url: file.url, fileKind: file.fileKind)
        moveCurrentAutosaveToBackground(for: shownSession)
        retainUnanchoredManagedSessionOwnership(
            for: session, location: loadLoc, identity: read.result.metadata.identity,
            sha256Digest: read.result.sha256Digest, preparedImageAssetAuthority: read.preparedAuthority
        )
        registry.setWarmSession(session, at: key); registry.setDetached(false, for: key)
        if windowState.missingFilePrompt?.fileURL.matchesPath(key) == true { windowState.missingFilePrompt = nil }
        recordKnownDiskText(file.text, for: key, sha256Digest: read.result.sha256Digest); setCurrentDocument(session)
        handleSessionAccess(url: key, isDirty: session.isDirty)
    }

    private func activateWarmOrRetiredSession(_ session: DocumentSession, canonicalURL key: URL, isRetired: Bool) {
        if isRetired { _ = advanceSessionLifecycle(for: session); registry.setWarmSession(session, at: key) }
        if session === shownSession {
            synchronizeWorkspaceTreeSelection(for: session)
            if isRetired {
                handleExternalChange(for: session, advancingDiskEvent: false); restoreRecoveryPrompt(for: session)
            }
        } else {
            moveCurrentAutosaveToBackground(for: shownSession); setCurrentDocument(session)
            handleExternalChange(for: session, advancingDiskEvent: false)
            if isRetired { restoreRecoveryPrompt(for: session) }
        }
        handleSessionAccess(url: key, isDirty: session.isDirty)
    }

    func setCurrentDocument(
        _ session: DocumentSession, synchronizingWorkspaceTree: Bool = true,
        requestingEditorFocus: Bool = WorkspaceSelectionFocus.requestsEditorFocus
    ) {
        guard shownSession !== session else { return }
        let previous = shownSession; moveCurrentAutosaveToBackground(for: shownSession)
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

    func closeWorkspace() {
        presentError(title: "Could Not Close Workspace") { try closeWorkspaceForReplacement() }
    }

    func closeWorkspaceForReplacement() throws {
        try validateWorkspaceMutationRecoveryStoresLoaded(at: workspaceRootURL ?? sessionStateURL(for: shownSession))
        guard registry.workspaceMutationNamespaceDepth == 0 else {
            let url = workspaceRootURL ?? sessionStateURL(for: shownSession)
                ?? shownSession.fileURL ?? URL(fileURLWithPath: "/")
            throw AppStateError.workspaceMutationInProgress(url)
        }
        let wsAuth = workspaceRootContext.workspaceSearchRootAuthority
        let blocking = registry.workspaceMutationRecoveries.values.filter { rec in
            if case .unavailable = rec { return true }
            if let wsAuth,
               rec.retainedCandidateLocations.contains(where: { $0.rootAuthority == wsAuth }) { return true }
            return rec.remainingSessions.contains { isOwnedByClosingWindow($0) || sessionBelongsToClosingRoot($0) }
        }.min {
            $0.sourceURL.absoluteString == $1.sourceURL.absoluteString
                ? $0.id.uuidString < $1.id.uuidString : $0.sourceURL.absoluteString < $1.sourceURL.absoluteString
        }
        if let blocking { throw MutErr.indeterminateSession(blocking.sourceURL) }
        let detachesSharedRoot = workspaceRootURL != nil && workspaceRootContext.facades.contains { $0 !== self }
        let rootSessions = registry.sessions(from: RegistrySessionSource.allManaged).filter {
            detachesSharedRoot ? isOwnedByClosingWindow($0) && !sessionBelongsToClosingRoot($0)
                : (isOwnedByClosingWindow($0) || sessionBelongsToClosingRoot($0))
        }.sorted {
            (sessionStateURL(for: $0)?.absoluteString ?? "").utf8
                .lexicographicallyPrecedes((sessionStateURL(for: $1)?.absoluteString ?? "").utf8)
        }
        let sessionsToClose = rootSessions.filter { !isPreservedForAnotherWindow($0) }
        let preservedRoot = rootSessions.filter { isPreservedForAnotherWindow($0) && sessionBelongsToClosingRoot($0) }
        let retirementPlans = try validateWorkspaceClosurePreflight(rootSessions: rootSessions,
                                                                    sessionsToClose: sessionsToClose)
        if detachesSharedRoot {
            if !sessionsToClose.isEmpty {
                for plan in retirementPlans {
                    assert(!plan.requiresWorkspaceAuthority, "A detach never retires a document the root owns")
                    beginEditorDocumentSessionRetirement(canonicalURL: plan.canonicalURL, session: plan.session,
                                                         installations: plan.installations,
                                                         securityScopedAuthorityOwner: nil)
                }
                releaseClosedWorkspaceSessions(sessionsToClose, retirementPlans: retirementPlans, closesRoot: false)
            }
            workspaceRootContext.detach(self)
            windowState.completionWorkspaceTask?.cancel(); windowState.completionWorkspaceTask = nil
            workspaceRootURL = nil; workspaceTree = nil; windowState.workspaceSearchRefreshIntent = nil
            windowState.completionWorkspace = .empty; windowState.completionWorkspaceBaseCache = nil
            teardownWorkspaceSearch(); notifyEditorFindWorkspaceDidClose()
            workspaceRootContext = WorkspaceRootContext(); connectWorkspaceRootContext(); return
        }
        commitWorkspaceClosure(sessions: sessionsToClose, retirementPlans: retirementPlans, preserving: preservedRoot)
    }

    func isPreservedForAnotherWindow(_ session: DocumentSession) -> Bool {
        if registry.connectedWindows.contains(where: { $0 !== windowState && $0.shownSession === session }) {
            return true
        }
        return registry.editorBindingInstallations.contains { inst, owner in
            guard owner === session, let win = registry.editorInstallationWindows[inst]?.window,
                  win !== windowState else { return false }
            return registry.connectedWindows.contains { $0 === win }
        }
    }

    private func validateWorkspaceClosurePreflight(
        rootSessions: [DocumentSession], sessionsToClose: [DocumentSession]
    ) throws -> [EditorDocumentRetirementPlan] {
        if let quarantined = rootSessions.first(where: { registry[$0].hasIndeterminateMutation }) {
            let url = sessionStateURL(for: quarantined) ?? quarantined
                .fileURL ?? workspaceRootURL ?? URL(fileURLWithPath: "/")
            throw MutErr.indeterminateSession(url)
        }
        let plans = workspaceRetirementPlans(for: sessionsToClose)
        var retiringIDs = Set(plans.map { ObjectIdentifier($0.session) })
        retiringIDs.formUnion(registry.table.urls.values.compactMap { rec in
            guard let ret = rec.retiredSession,
                  sessionsToClose.contains(where: { $0 === ret.session }) else { return nil }
            return ObjectIdentifier(ret.session)
        })
        if let conflictURL = firstUnretirableExternalConflict(excluding: retiringIDs, among: rootSessions) {
            throw AppStateError.unresolvedExternalChange(conflictURL)
        }
        if let qSession = rootSessions.first(where: {
            !retiringIDs.contains(ObjectIdentifier($0)) && registry[$0].indeterminateWrite != nil
        }) {
            let rec = registry[qSession]
            guard let ctx = rec.indeterminateWriteContext, let result = rec.indeterminateWrite else {
                throw AppStateError.invalidSessionIdentity(
                    sessionStateURL(for: qSession) ?? qSession.fileURL ?? URL(fileURLWithPath: "/")
                )
            }
            throw MarkdownFileStoreError.writeRequiresReconciliation(ctx.location.fileURL, result)
        }
        if let detached = plans.first(where: { registry[$0.canonicalURL].isDetached }) {
            throw AppStateError.missingFile(detached.canonicalURL)
        }
        for session in rootSessions where !retiringIDs.contains(ObjectIdentifier(session)) && session.isDirty {
            try save(session: session)
        }
        return plans
    }

    private func workspaceRetirementPlans(for sessions: [DocumentSession]) -> [EditorDocumentRetirementPlan] {
        let wsAuth = workspaceRootContext.workspaceSearchRootAuthority
        return sessions.compactMap { session in
            let id = ObjectIdentifier(session)
            guard let canonicalURL = sessionStateURL(for: session),
                  let retainedLoc = retainedManagedSessionLocation(for: session) else { return nil }
            let installations = Set(registry.editorBindingInstallations.compactMap { inst, owner in
                (owner === session && registry[id].bindingID == inst.bindingID
                    && registry.editorDocumentBindingSessions[inst.bindingID] === session) ? inst : nil
            })
            guard !installations.isEmpty else { return nil }
            let needsAuth: Bool = if retainedLoc.rootAuthority == wsAuth {
                true
            } else if case let .proven(proof)? = registry[id].unanchoredOwnershipProof {
                proof.installedWorkspaceLocation?.rootAuthority == wsAuth
            } else { false }
            if let existing = registry[canonicalURL].retiredSession, existing.session === session,
               installations.isSubset(of: existing.awaitingInstallations), !needsAuth { return nil }
            return .init(canonicalURL: canonicalURL, session: session, installations: installations,
                         requiresWorkspaceAuthority: needsAuth)
        }
    }

    private func commitWorkspaceClosure(
        sessions: [DocumentSession], retirementPlans: [EditorDocumentRetirementPlan],
        preserving preservedSessions: [DocumentSession]
    ) {
        _ = advanceWorkspaceGeneration()
        workspaceRootContext.workspaceReloadTask?.cancel(); workspaceRootContext.workspaceReloadTask = nil
        windowState.completionWorkspaceTask?.cancel(); windowState.completionWorkspaceTask = nil
        workspaceRootContext.workspaceWatcher?.stop(); workspaceRootContext.workspaceWatcher = nil
        let active = workspaceRootContext.workspaceAccess; workspaceRootContext.workspaceAccess = nil
        let owner = active.map(RetiredWorkspaceAuthorityOwner.init(authority:))
        if let owner {
            for session in preservedSessions
                where !registry[session].retainedAuthorityOwners.contains(where: { $0 === owner })
            {
                owner.retain(session); registry[session].retainedAuthorityOwners.append(owner)
            }
        }
        for plan in retirementPlans {
            beginEditorDocumentSessionRetirement(
                canonicalURL: plan.canonicalURL, session: plan.session, installations: plan.installations,
                securityScopedAuthorityOwner: plan.requiresWorkspaceAuthority ? owner : nil
            )
        }
        if !retirementPlans.contains(where: \.requiresWorkspaceAuthority) { owner?.stopIfUnused() }
        workspaceRootURL = nil; workspaceTree = nil; workspaceRootContext.workspaceSnapshot = nil
        workspaceRootContext.workspaceSearchRootAuthority = nil
        workspaceRootContext.workspaceInstalledCaptureGeneration = nil; windowState.workspaceSearchRefreshIntent = nil
        windowState.completionWorkspace = .empty; windowState.completionWorkspaceBaseCache = nil
        resetWorkspaceSearchUIState(); notifyEditorFindWorkspaceDidClose()
        releaseClosedWorkspaceSessions(sessions, retirementPlans: retirementPlans, closesRoot: true)
        let ctx = workspaceRootContext; ctx.detach(self)
        if let auth = ctx.registrationAuthority { registry.workspaceRoots[auth] = nil; ctx.registrationAuthority = nil }
        if ctx.workspaceImageAssetInsertionCount > 0 {
            let next = WorkspaceRootContext(); next.workspaceGeneration = ctx.workspaceGeneration
            next.workspaceReloadPostProofHook = ctx.workspaceReloadPostProofHook
            next.workspaceReloadPostLoadHook = ctx.workspaceReloadPostLoadHook
            next.workspaceReloadPostPrepareHook = ctx.workspaceReloadPostPrepareHook
            next.editorImageAssetDiscardEventHandler = ctx.editorImageAssetDiscardEventHandler
            workspaceRootContext = next; connectWorkspaceRootContext()
        }
    }

    private func releaseClosedWorkspaceSessions(
        _ sessions: [DocumentSession], retirementPlans: [EditorDocumentRetirementPlan], closesRoot: Bool
    ) {
        let releasesShown = closesRoot || sessions.contains { $0 === shownSession }
        let retiredIDs = Set(registry.table.urls.values
            .compactMap { $0.retiredSession.map { ObjectIdentifier($0.session) } })
        let proofRetained = retiredIDs
            .union(registry.sessions(from: [.fileBackedWindowDocuments]).map(ObjectIdentifier.init))
        if releasesShown, !retiredIDs.contains(ObjectIdentifier(shownSession)),
           (KeyWindowRouter.shared.home(for: registry) ?? self) === self
        { registry.autosaveTask?.cancel(); registry.autosaveTask = nil }
        for session in sessions where !retiredIDs.contains(ObjectIdentifier(session)) {
            cancelBackgroundAutosave(for: session); removeEditorDocumentBindingRegistration(for: session)
        }
        for session in sessions {
            guard let url = sessionStateURL(for: session) else { continue }
            registry.setWarmSession(nil, at: url); registry.sessionPolicy.remove(url)
        }
        for session in sessions where !proofRetained.contains(ObjectIdentifier(session)) {
            let id = ObjectIdentifier(session); registry[id].anchoredFileBinding = nil
            registry[id].unanchoredOwnershipProof = nil; discardEditorImageAssetDocumentAuthority(for: session)
            registry.set(\.indeterminateWrite, nil, for: id); registry[id].indeterminateWriteContext = nil
        }
        pruneMetadataAfterRootRelease(releasing: sessions)
        if releasesShown {
            windowState.clearAllFilePrompts(); windowState.indeterminateFileWriteReconciliationPrompt = nil
            restoreRecoveryPrompt(for: shownSession)
            if registry[shownSession].indeterminateWrite != nil {
                refreshIndeterminateFileWriteReconciliation(for: shownSession)
            }
        }
        retirementPlans.forEach { finishRetiredEditorDocumentSessionIfPossible(for: $0.session) }
        sessions.forEach { releaseRetainedWorkspaceAuthorityIfUnreferenced(for: $0) }
    }
}
