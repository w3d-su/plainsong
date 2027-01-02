import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func closeWorkspace() {
        do {
            try closeWorkspaceForReplacement()
        } catch {
            present(error, title: "Could Not Close Workspace")
        }
    }

    // `beforeClosing` runs after every check and save that can refuse the close. If it throws,
    // the workspace and the shown document stay open.
    // swiftlint:disable:next function_body_length
    func closeWorkspaceForReplacement(beforeClosing: () throws -> Void = {}) throws {
        try validateWorkspaceMutationRecoveryStoresLoaded(
            at: workspaceRootURL ?? sessionStateURL(for: shownSession)
        )
        guard registry.workspaceMutationNamespaceDepth == 0 else {
            throw AppStateError.workspaceMutationInProgress(
                workspaceRootURL ?? sessionStateURL(for: shownSession) ?? shownSession.fileURL
                    ?? URL(fileURLWithPath: "/")
            )
        }
        if let recovery = nextWorkspaceMutationRecoveryBlockingClosure() {
            throw WorkspaceMutationError.indeterminateSession(recovery.sourceURL)
        }
        let detachesSharedRoot = sharesWorkspaceRootWithAnotherWindow
        // D1b: preflight and release only this root. Another root's fence, quarantine,
        // or conflict must not block, and must not be swept up with this close.
        let rootSessions = workspaceSessionsForRootPreflight(detachingSharedRoot: detachesSharedRoot)
        let sessionsToClose = rootSessions.filter { !isPreservedForAnotherWindow($0) }
        // Another window keeps these. Only a session the root's authority proves it owns
        // keeps the root's grant; the window's own document from elsewhere does not.
        let preservedRootSessions = rootSessions.filter {
            isPreservedForAnotherWindow($0) && sessionBelongsToClosingRoot($0)
        }
        if let quarantinedSession = rootSessions.first(where: {
            registry.table[session: ObjectIdentifier($0)].hasIndeterminateMutation
        }) {
            throw WorkspaceMutationError.indeterminateSession(
                sessionStateURL(for: quarantinedSession)
                    ?? quarantinedSession.fileURL
                    ?? workspaceRootURL
                    ?? URL(fileURLWithPath: "/")
            )
        }
        let retirementPlans = try workspaceRetirementPlans(for: sessionsToClose)
        var retiringSessionIdentities = Set(retirementPlans.map {
            ObjectIdentifier($0.session)
        })
        retiringSessionIdentities.formUnion(registry.table.urls.values.compactMap { record in
            guard let retirement = record.retiredSession else { return nil }
            return sessionsToClose.contains { $0 === retirement.session } ? ObjectIdentifier(retirement.session) : nil
        })

        if let conflictURL = firstUnretirableExternalConflict(
            excluding: retiringSessionIdentities,
            among: rootSessions
        ) {
            throw AppStateError.unresolvedExternalChange(conflictURL)
        }

        if let quarantinedSession = rootSessions.first(where: { session in
            !retiringSessionIdentities.contains(ObjectIdentifier(session))
                && registry.table[session: ObjectIdentifier(session)].indeterminateWrite != nil
        }) {
            let sessionIdentity = ObjectIdentifier(quarantinedSession)
            let result = registry.table[session: sessionIdentity].indeterminateWrite!
            guard let context = registry.table[session: sessionIdentity].indeterminateWriteContext else {
                throw AppStateError.invalidSessionIdentity(
                    sessionStateURL(for: quarantinedSession)
                        ?? quarantinedSession.fileURL
                        ?? URL(fileURLWithPath: "/")
                )
            }
            throw MarkdownFileStoreError.writeRequiresReconciliation(
                context.location.fileURL,
                result
            )
        }
        if let detachedPlan = retirementPlans.first(where: { plan in
            registry.table[url: plan.canonicalURL].isDetached
        }) {
            throw AppStateError.missingFile(detachedPlan.canonicalURL)
        }

        for session in rootSessions
            where !retiringSessionIdentities.contains(ObjectIdentifier(session)) && session.isDirty
        {
            try save(session: session)
        }
        try beforeClosing()
        if detachesSharedRoot {
            // D1c: the root, its sessions, and its scope stay with the other participants.
            // This window still retires and releases its own documents the root does not own.
            releaseSessionsLeavingSharedRoot(sessionsToClose, retirementPlans: retirementPlans)
            detachSharedWorkspaceRoot()
            return
        }
        commitWorkspaceClosure(
            sessions: sessionsToClose,
            retirementPlans: retirementPlans,
            preserving: preservedRootSessions
        )
    }

    /// Whether closing this workspace leaves the session in the warm cache.
    func remainsWarmAfterWorkspaceReplacement(_ session: DocumentSession) -> Bool {
        isPreservedForAnotherWindow(session)
            || !workspaceSessionsForRootPreflight(detachingSharedRoot: sharesWorkspaceRootWithAnotherWindow)
            .contains { $0 === session }
    }

    /// The closing window's own document still releases with its root. Another window's
    /// shown session, or a live installation that window holds, stays out of the set.
    func isPreservedForAnotherWindow(_ session: DocumentSession) -> Bool {
        if registry.connectedWindows.contains(where: { window in
            window !== windowState && window.shownSession === session
        }) {
            return true
        }
        return registry.editorBindingInstallations.contains { installation, owner in
            guard owner === session,
                  let window = registry.editorInstallationWindows[installation]?.window,
                  window !== windowState
            else { return false }
            return registry.connectedWindows.contains { $0 === window }
        }
    }
}

@MainActor
private extension AppState {
    var sharesWorkspaceRootWithAnotherWindow: Bool {
        workspaceRootURL != nil && workspaceRootContext.facades.contains { $0 !== self }
    }

    /// Root closure covers the closing window's own document and installations and the
    /// root's sessions, preserved ones included (`isCoveredByWorkspaceClosure`). Without a
    /// root, replacement retires only this window's shown and installed documents. A
    /// participant leaving a shared root covers only its own documents the root does not own.
    func workspaceSessionsForRootPreflight(detachingSharedRoot: Bool) -> [DocumentSession] {
        registry.sessions(from: [
            .warmCache, .retired, .editorBindings, .editorInstallations, .mutationRecovery, .fileBackedWindowDocuments,
        ]).filter { session in
            detachingSharedRoot
                ? isOwnedByClosingWindow(session) && !sessionBelongsToClosingRoot(session)
                : isCoveredByWorkspaceClosure(session)
        }.sorted { first, second in
            sessionClosureIdentity(first).utf8.lexicographicallyPrecedes(
                sessionClosureIdentity(second).utf8
            )
        }
    }

    func sessionClosureIdentity(_ session: DocumentSession) -> String {
        sessionStateURL(for: session)?.absoluteString ?? ""
    }

    func workspaceRetirementPlans(
        for sessions: [DocumentSession]
    ) throws -> [EditorDocumentRetirementPlan] {
        let workspaceAuthority = workspaceRootContext.workspaceSearchRootAuthority
        var owners: [URL: DocumentSession] = registry.table.urls.compactMapValues { $0.retiredSession?.session }
        return try sessions.compactMap { session in
            let sessionIdentity = ObjectIdentifier(session)
            guard let canonicalURL = sessionStateURL(for: session),
                  let retainedLocation = retainedManagedSessionLocation(for: session)
            else {
                return nil
            }

            let installations = registry.editorBindingInstallations.reduce(
                into: Set<EditorDocumentBindingInstallation>()
            ) { result, entry in
                let (installation, owner) = entry
                guard owner === session,
                      registry.table[session: sessionIdentity].bindingID == installation.bindingID,
                      registry.editorDocumentBindingSessions[installation.bindingID] === session
                else {
                    return
                }
                result.insert(installation)
            }
            guard !installations.isEmpty else { return nil }
            // A second switch can arrive before the previous editor has let go. Refuse
            // before transferring any scope or trying to retire two sessions at one URL.
            if let owner = owners.updateValue(session, forKey: canonicalURL), owner !== session {
                throw AppStateError.duplicateSessionOwnership(canonicalURL)
            }
            let requiresWorkspaceAuthority: Bool = if retainedLocation.rootAuthority == workspaceAuthority {
                true
            } else if case let .proven(proof)? =
                registry.table[session: sessionIdentity].unanchoredOwnershipProof
            {
                proof.installedWorkspaceLocation?.rootAuthority ==
                    workspaceAuthority
            } else {
                false
            }
            if let existingRetirement = registry.table[url: canonicalURL].retiredSession,
               existingRetirement.session === session,
               installations.isSubset(of: existingRetirement.awaitingInstallations),
               !requiresWorkspaceAuthority
            {
                // A later standalone replacement can enumerate an already-retired
                // session through its still-live editor registrations. With no new
                // installation or workspace authority to transfer, this is not a new
                // lifecycle boundary and must not supersede the reactivation read.
                return nil
            }
            return EditorDocumentRetirementPlan(
                canonicalURL: canonicalURL,
                session: session,
                installations: installations,
                requiresWorkspaceAuthority: requiresWorkspaceAuthority
            )
        }
    }

    func commitWorkspaceClosure(
        sessions: [DocumentSession],
        retirementPlans: [EditorDocumentRetirementPlan],
        preserving preservedSessions: [DocumentSession]
    ) {
        _ = advanceWorkspaceGeneration()
        workspaceRootContext.workspaceReloadTask?.cancel()
        workspaceRootContext.workspaceReloadTask = nil
        windowState.completionWorkspaceTask?.cancel()
        windowState.completionWorkspaceTask = nil
        workspaceRootContext.workspaceWatcher?.stop()
        workspaceRootContext.workspaceWatcher = nil
        transferWorkspaceAuthority(to: retirementPlans, preserving: preservedSessions)
        clearClosedWorkspaceState(
            sessions: sessions,
            retirementPlans: retirementPlans
        )
        let context = workspaceRootContext
        context.detach(self)
        if let authority = context.registrationAuthority {
            registry.workspaceRoots[authority] = nil
            context.registrationAuthority = nil
        }
        // An image placement still running holds its fence on the closed root's context.
        // Reusing that context would refuse the next workspace's file operations until the
        // old placement returns.
        if context.workspaceImageAssetInsertionCount > 0 {
            let replacement = WorkspaceRootContext()
            replacement.workspaceGeneration = context.workspaceGeneration
            replacement.workspaceReloadPostProofHook = context.workspaceReloadPostProofHook
            replacement.workspaceReloadPostLoadHook = context.workspaceReloadPostLoadHook
            replacement.workspaceReloadPostPrepareHook = context.workspaceReloadPostPrepareHook
            replacement.editorImageAssetDiscardEventHandler = context.editorImageAssetDiscardEventHandler
            workspaceRootContext = replacement
            connectWorkspaceRootContext()
        }
    }

    func transferWorkspaceAuthority(
        to retirementPlans: [EditorDocumentRetirementPlan],
        preserving preservedSessions: [DocumentSession]
    ) {
        let activeAuthority = workspaceRootContext.workspaceAccess
        workspaceRootContext.workspaceAccess = nil
        let authorityOwner = activeAuthority.map(RetiredWorkspaceAuthorityOwner.init(authority:))

        if let authorityOwner {
            for session in preservedSessions {
                retainWorkspaceAuthority(authorityOwner, for: session)
            }
        }
        for plan in retirementPlans {
            beginEditorDocumentSessionRetirement(
                canonicalURL: plan.canonicalURL,
                session: plan.session,
                installations: plan.installations,
                securityScopedAuthorityOwner: plan.requiresWorkspaceAuthority ? authorityOwner : nil
            )
        }

        if !retirementPlans.contains(where: \.requiresWorkspaceAuthority) {
            authorityOwner?.stopIfUnused()
        }
    }

    func clearClosedWorkspaceState(
        sessions: [DocumentSession],
        retirementPlans: [EditorDocumentRetirementPlan]
    ) {
        workspaceRootURL = nil
        workspaceTree = nil
        workspaceRootContext.workspaceSnapshot = nil
        workspaceRootContext.workspaceSearchRootAuthority = nil
        workspaceRootContext.workspaceInstalledCaptureGeneration = nil
        windowState.workspaceSearchRefreshIntent = nil
        windowState.completionWorkspace = .empty
        windowState.completionWorkspaceBaseCache = nil
        // Close/switch clears query chrome and mode; Files/Search mode flip does not.
        resetWorkspaceSearchUIState()
        notifyEditorFindWorkspaceDidClose()
        releaseClosedWorkspaceSessions(sessions, retirementPlans: retirementPlans, closesRoot: true)
    }

    /// A participant leaving a shared root retires and releases only its own documents the
    /// root does not own. The root's sessions, scope, watcher and generation stay with the
    /// context, so no authority moves and the generation does not advance.
    func releaseSessionsLeavingSharedRoot(
        _ sessions: [DocumentSession],
        retirementPlans: [EditorDocumentRetirementPlan]
    ) {
        guard !sessions.isEmpty else { return }
        for plan in retirementPlans {
            assert(!plan.requiresWorkspaceAuthority, "A detach never retires a document the root owns")
            beginEditorDocumentSessionRetirement(
                canonicalURL: plan.canonicalURL,
                session: plan.session,
                installations: plan.installations,
                securityScopedAuthorityOwner: nil
            )
        }
        releaseClosedWorkspaceSessions(sessions, retirementPlans: retirementPlans, closesRoot: false)
    }

    /// Releases the sessions leaving with a closure. A shared-root detach keeps the window's
    /// foreground work and prompts unless its shown document is one of those sessions.
    func releaseClosedWorkspaceSessions(
        _ sessions: [DocumentSession],
        retirementPlans: [EditorDocumentRetirementPlan],
        closesRoot: Bool
    ) {
        let releasesShownSession = closesRoot || sessions.contains { $0 === shownSession }
        let retainedSessionIdentities = Set(registry.table.urls.values.compactMap {
            $0.retiredSession.map { ObjectIdentifier($0.session) }
        })
        var proofRetainedSessionIdentities = retainedSessionIdentities
        for session in registry.sessions(from: [.windowDocuments]) {
            proofRetainedSessionIdentities.insert(ObjectIdentifier(session))
        }
        if releasesShownSession {
            cancelForegroundWorkForClosedShownDocument(retaining: retainedSessionIdentities)
        }
        for session in sessions where !retainedSessionIdentities.contains(ObjectIdentifier(session)) {
            let sessionIdentity = ObjectIdentifier(session)
            let autosave = registry.table[session: sessionIdentity].autosaveTask
            registry.table[session: sessionIdentity].autosaveTask = nil
            autosave?.task.cancel()
            removeEditorDocumentBindingRegistration(for: session)
        }
        for session in sessions {
            guard let url = sessionStateURL(for: session) else { continue }
            registry.setWarmSession(nil, at: url)
            registry.sessionPolicy.remove(url)
        }
        for session in sessions
            where !proofRetainedSessionIdentities.contains(ObjectIdentifier(session))
        {
            let sessionIdentity = ObjectIdentifier(session)
            registry.table[session: sessionIdentity].anchoredFileBinding = nil
            registry.table[session: sessionIdentity].unanchoredOwnershipProof = nil
            discardEditorImageAssetDocumentAuthority(for: session)
            registry.setIndeterminateWrite(nil, for: sessionIdentity)
            registry.table[session: sessionIdentity].indeterminateWriteContext = nil
        }
        pruneMetadataAfterRootRelease(releasing: sessions)
        if releasesShownSession {
            resetWindowPromptsAfterClosure()
        }

        for plan in retirementPlans {
            finishRetiredEditorDocumentSessionIfPossible(for: plan.session)
        }
        for session in sessions {
            releaseRetainedWorkspaceAuthorityIfUnreferenced(for: session)
        }
    }

    /// The shared foreground autosave serves the home façade's document
    /// (`scheduleAutosave()`), so a sibling's close leaves it running.
    func cancelForegroundWorkForClosedShownDocument(retaining retainedSessionIdentities: Set<ObjectIdentifier>) {
        guard !retainedSessionIdentities.contains(ObjectIdentifier(shownSession)) else { return }
        if (KeyWindowRouter.shared.home(for: registry) ?? self) === self {
            registry.autosaveTask?.cancel()
            registry.autosaveTask = nil
        }
    }

    func resetWindowPromptsAfterClosure() {
        windowState.externalChangePrompt = nil
        windowState.missingFilePrompt = nil
        windowState.indeterminateFileWriteReconciliationPrompt = nil
        restoreRecoveryPrompt(for: shownSession)
        if registry.table[session: ObjectIdentifier(shownSession)].indeterminateWrite != nil {
            refreshIndeterminateFileWriteReconciliation(for: shownSession)
        }
    }
}

private struct EditorDocumentRetirementPlan {
    let canonicalURL: URL
    let session: DocumentSession
    let installations: Set<EditorDocumentBindingInstallation>
    let requiresWorkspaceAuthority: Bool
}
