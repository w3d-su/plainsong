import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

private struct EditorDocumentRetirementPlan {
    let canonicalURL: URL, session: DocumentSession
    let installations: Set<EditorDocumentBindingInstallation>, requiresWorkspaceAuthority: Bool
}

@MainActor
extension AppState {
    func closeWorkspace() {
        presentError(title: "Could Not Close Workspace") { try closeWorkspaceForReplacement() }
    }

    func closeWorkspaceForReplacement() throws {
        try validateWorkspaceMutationRecoveryStoresLoaded(at: workspaceRootURL ?? sessionStateURL(for: shownSession))
        guard registry.workspaceMutationNamespaceDepth == 0 else {
            let url = workspaceRootURL ?? sessionStateURL(for: shownSession) ?? shownSession
                .fileURL ?? URL(fileURLWithPath: "/")
            throw AppStateError.workspaceMutationInProgress(url)
        }
        if let recovery = nextWorkspaceMutationRecoveryBlockingClosure() {
            throw MutErr.indeterminateSession(recovery.sourceURL)
        }
        let detachesSharedRoot = workspaceRootURL != nil && workspaceRootContext.facades.contains { $0 !== self }
        let rootSessions = workspaceSessionsForRootPreflight(detachingSharedRoot: detachesSharedRoot)
        let sessionsToClose = rootSessions.filter { !isPreservedForAnotherWindow($0) }
        let preservedRoot = rootSessions.filter { isPreservedForAnotherWindow($0) && sessionBelongsToClosingRoot($0) }
        let retirementPlans = try validateWorkspaceClosurePreflight(
            rootSessions: rootSessions, sessionsToClose: sessionsToClose
        )
        if detachesSharedRoot {
            releaseSessionsLeavingSharedRoot(sessionsToClose, retirementPlans: retirementPlans)
            detachSharedWorkspaceRoot(); return
        }
        commitWorkspaceClosure(sessions: sessionsToClose, retirementPlans: retirementPlans, preserving: preservedRoot)
    }

    func isPreservedForAnotherWindow(_ session: DocumentSession) -> Bool {
        if registry.connectedWindows
            .contains(where: { $0 !== windowState && $0.shownSession === session }) { return true }
        return registry.editorBindingInstallations.contains { inst, owner in
            guard owner === session, let win = registry.editorInstallationWindows[inst]?.window, win !== windowState
            else { return false }
            return registry.connectedWindows.contains { $0 === win }
        }
    }
}

@MainActor
private extension AppState {
    func validateWorkspaceClosurePreflight(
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

    func workspaceSessionsForRootPreflight(detachingSharedRoot: Bool) -> [DocumentSession] {
        registry.sessions(from: [
            .warmCache, .retired, .editorBindings, .editorInstallations, .mutationRecovery, .fileBackedWindowDocuments,
        ]).filter { session in
            detachingSharedRoot
                ? isOwnedByClosingWindow(session) && !sessionBelongsToClosingRoot(session)
                : isCoveredByWorkspaceClosure(session)
        }.sorted {
            (sessionStateURL(for: $0)?.absoluteString ?? "").utf8
                .lexicographicallyPrecedes((sessionStateURL(for: $1)?.absoluteString ?? "").utf8)
        }
    }

    func workspaceRetirementPlans(for sessions: [DocumentSession]) -> [EditorDocumentRetirementPlan] {
        let wsAuth = workspaceRootContext.workspaceSearchRootAuthority
        return sessions.compactMap { session in
            let id = ObjectIdentifier(session)
            guard let canonicalURL = sessionStateURL(for: session),
                  let retainedLoc = retainedManagedSessionLocation(for: session)
            else { return nil }
            let installations = Set(registry.editorBindingInstallations.compactMap { inst, owner in
                (owner === session && registry[id].bindingID == inst.bindingID
                    && registry.editorDocumentBindingSessions[inst.bindingID] === session) ? inst : nil
            })
            guard !installations.isEmpty else { return nil }
            let needsAuth: Bool =
                if retainedLoc.rootAuthority == wsAuth {
                    true
                } else if case let .proven(proof)? = registry[id].unanchoredOwnershipProof {
                    proof.installedWorkspaceLocation?.rootAuthority == wsAuth
                } else {
                    false
                }
            if let existing = registry[canonicalURL].retiredSession, existing.session === session,
               installations.isSubset(of: existing.awaitingInstallations), !needsAuth
            { return nil }
            return .init(
                canonicalURL: canonicalURL, session: session,
                installations: installations, requiresWorkspaceAuthority: needsAuth
            )
        }
    }

    func commitWorkspaceClosure(
        sessions: [DocumentSession], retirementPlans: [EditorDocumentRetirementPlan],
        preserving preservedSessions: [DocumentSession]
    ) {
        _ = advanceWorkspaceGeneration()
        workspaceRootContext.workspaceReloadTask?.cancel(); workspaceRootContext.workspaceReloadTask = nil
        windowState.completionWorkspaceTask?.cancel(); windowState.completionWorkspaceTask = nil
        workspaceRootContext.workspaceWatcher?.stop(); workspaceRootContext.workspaceWatcher = nil
        transferWorkspaceAuthority(to: retirementPlans, preserving: preservedSessions)
        clearClosedWorkspaceState(sessions: sessions, retirementPlans: retirementPlans)
        let ctx = workspaceRootContext; ctx.detach(self)
        if let auth = ctx.registrationAuthority { registry.workspaceRoots[auth] = nil; ctx.registrationAuthority = nil }
        if ctx.workspaceImageAssetInsertionCount > 0 {
            let next = WorkspaceRootContext()
            next.workspaceGeneration = ctx.workspaceGeneration
            next.workspaceReloadPostProofHook = ctx.workspaceReloadPostProofHook
            next.workspaceReloadPostLoadHook = ctx.workspaceReloadPostLoadHook
            next.workspaceReloadPostPrepareHook = ctx.workspaceReloadPostPrepareHook
            next.editorImageAssetDiscardEventHandler = ctx.editorImageAssetDiscardEventHandler
            workspaceRootContext = next; connectWorkspaceRootContext()
        }
    }

    func transferWorkspaceAuthority(
        to retirementPlans: [EditorDocumentRetirementPlan], preserving preservedSessions: [DocumentSession]
    ) {
        let active = workspaceRootContext.workspaceAccess; workspaceRootContext.workspaceAccess = nil
        let owner = active.map(RetiredWorkspaceAuthorityOwner.init(authority:))
        if let owner { for session in preservedSessions {
            retainWorkspaceAuthority(owner, for: session)
        } }
        for plan in retirementPlans {
            beginEditorDocumentSessionRetirement(
                canonicalURL: plan.canonicalURL, session: plan.session, installations: plan.installations,
                securityScopedAuthorityOwner: plan.requiresWorkspaceAuthority ? owner : nil
            )
        }
        if !retirementPlans.contains(where: \.requiresWorkspaceAuthority) { owner?.stopIfUnused() }
    }

    func clearClosedWorkspaceState(sessions: [DocumentSession], retirementPlans: [EditorDocumentRetirementPlan]) {
        workspaceRootURL = nil; workspaceTree = nil
        workspaceRootContext.workspaceSnapshot = nil; workspaceRootContext.workspaceSearchRootAuthority = nil
        workspaceRootContext.workspaceInstalledCaptureGeneration = nil; windowState.workspaceSearchRefreshIntent = nil
        windowState.completionWorkspace = .empty; windowState.completionWorkspaceBaseCache = nil
        resetWorkspaceSearchUIState(); notifyEditorFindWorkspaceDidClose()
        releaseClosedWorkspaceSessions(sessions, retirementPlans: retirementPlans, closesRoot: true)
    }

    func releaseSessionsLeavingSharedRoot(
        _ sessions: [DocumentSession],
        retirementPlans: [EditorDocumentRetirementPlan]
    ) {
        guard !sessions.isEmpty else { return }
        for plan in retirementPlans {
            assert(!plan.requiresWorkspaceAuthority, "A detach never retires a document the root owns")
            beginEditorDocumentSessionRetirement(
                canonicalURL: plan.canonicalURL, session: plan.session,
                installations: plan.installations, securityScopedAuthorityOwner: nil
            )
        }
        releaseClosedWorkspaceSessions(sessions, retirementPlans: retirementPlans, closesRoot: false)
    }

    func releaseClosedWorkspaceSessions(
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
            let id = ObjectIdentifier(session)
            registry[id].anchoredFileBinding = nil; registry[id].unanchoredOwnershipProof = nil
            discardEditorImageAssetDocumentAuthority(for: session)
            registry.setIndeterminateWrite(nil, for: id); registry[id].indeterminateWriteContext = nil
        }
        pruneMetadataAfterRootRelease(releasing: sessions)
        if releasesShown {
            windowState.clearAllFilePrompts(); windowState.indeterminateFileWriteReconciliationPrompt = nil
            restoreRecoveryPrompt(for: shownSession)
            if registry[shownSession]
                .indeterminateWrite != nil { refreshIndeterminateFileWriteReconciliation(for: shownSession) }
        }
        for plan in retirementPlans {
            finishRetiredEditorDocumentSessionIfPossible(for: plan.session)
        }
        for session in sessions {
            releaseRetainedWorkspaceAuthorityIfUnreferenced(for: session)
        }
    }
}
