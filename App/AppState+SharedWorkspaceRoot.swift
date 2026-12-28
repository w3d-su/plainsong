import Foundation
import MarkdownCore
import WorkspaceKit

struct WorkspaceRootReference { weak var context: WorkspaceRootContext? }

struct WorkspaceRootOpenConflict: LocalizedError, @unchecked Sendable {
    let message: String, target: RegisteredWindowState
    var errorDescription: String? {
        message
    }
}

private final class WorkspaceEventWatcherBox: @unchecked Sendable { weak var watcher: WorkspaceEventWatcher? }

@MainActor
extension AppDocumentRegistry {
    var activeWorkspaceRoots: [WorkspaceRootContext] {
        workspaceRoots = workspaceRoots.filter { $0.value.context != nil }
        return workspaceRoots.values.compactMap(\.context)
    }
}

@MainActor
extension AppState {
    var sharedWorkspaceFacades: [AppState] {
        let facades = workspaceRootContext.facades; return facades.isEmpty ? [self] : facades
    }

    func connectWorkspaceRootContext() {
        let ctx = workspaceRootContext; ctx.attach(self)
        ctx.onExportHTMLContextChange = { [weak self, weak ctx] reason, _, _ in
            guard let ctx else { return }
            let peers = ctx.facades
            if peers.isEmpty {
                self?.noteExportHTMLContextChange(reason)
            } else {
                for peer in peers {
                    peer.noteExportHTMLContextChange(reason)
                }
            }
        }
    }

    func matchingWorkspaceRoot(for url: URL) -> WorkspaceRootContext? {
        registry.activeWorkspaceRoots.first { ctx in
            guard !ctx.facades.isEmpty, let auth = ctx.registrationAuthority else { return false }
            return (try? auth.proveSelectedSpellingNamesCapturedIdentity(selectedRootURL: url)) != nil
        }
    }

    func detachSharedWorkspaceRoot() {
        workspaceRootContext.detach(self)
        windowState.completionWorkspaceTask?.cancel(); windowState.completionWorkspaceTask = nil
        workspaceRootURL = nil; workspaceTree = nil; windowState.workspaceSearchRefreshIntent = nil
        windowState.completionWorkspace = .empty; windowState.completionWorkspaceBaseCache = nil
        teardownWorkspaceSearch(); notifyEditorFindWorkspaceDidClose()
        workspaceRootContext = WorkspaceRootContext(); connectWorkspaceRootContext()
    }

    func installSharedWorkspaceTreeIfReady() {
        let ctx = workspaceRootContext
        guard let snapshot = ctx.workspaceSnapshot,
              ctx.workspaceInstalledCaptureGeneration == ctx.workspaceGeneration
        else {
            if ctx.workspaceSnapshot == nil, ctx.workspaceReloadTask == nil, let root = workspaceRootURL {
                scheduleWorkspaceReload(root: root, selectFirstIfNeeded: true, errorTitle: "Could Not Open Workspace")
            }
            return
        }
        workspaceTree = WorkspaceFileTree.reconcile(
            previous: workspaceTree, snapshot: snapshot, options: .init(showAllFiles: windowState.showAllFiles)
        )
        let gen = ctx.workspaceGeneration
        Task { @MainActor [weak self, weak ctx] in
            guard let self, let ctx else { return }
            do {
                try await reconcileSharedWorkspaceWindow(context: ctx, generation: gen)
            } catch is CancellationError {} catch {
                guard workspaceRootContext === ctx, workspaceRootURL != nil else { return }
                present(error, title: "Could Not Open Workspace")
            }
        }
    }

    func reconcileSharedWorkspaceWindow(context: WorkspaceRootContext, generation: UInt64) async throws {
        while true {
            guard workspaceRootContext === context, workspaceRootURL != nil,
                  context.workspaceGeneration == generation, context.workspaceInstalledCaptureGeneration == generation,
                  let snapshot = context.workspaceSnapshot, let auth = context.workspaceSearchRootAuthority
            else { throw CancellationError() }
            try Task.checkCancellation()
            let (session, state, filter, prevTree) = (
                shownSession, workspaceReloadCurrentSessionState(), windowState.showAllFiles, workspaceTree
            )
            var tree = WorkspaceFileTree.reconcile(
                previous: prevTree,
                snapshot: snapshot,
                options: .init(showAllFiles: filter)
            )
            let disp = try await prepareWorkspaceReloadCurrentDocumentDisposition(tree: tree, rootAuthority: auth)
            guard workspaceRootContext === context, workspaceRootURL != nil, context.workspaceGeneration == generation
            else { throw CancellationError() }
            guard shownSession === session, workspaceReloadCurrentSessionState() == state,
                  windowState.showAllFiles == filter, workspaceTree == prevTree
            else { continue }
            switch disp {
            case let .present(nodeID): tree.selectNode(id: nodeID)
            case let .missing(session, key): markSessionDetachedFromMissingFile(session, url: key); tree
                .selectNode(id: nil)
            case .unrelated: break
            }
            workspaceTree = tree; scheduleCompletionWorkspaceRefresh(workspaceGeneration: generation)
            resumePendingWorkspaceSearchFromUIIfNeeded()
            resumeWorkspaceSearchRefreshIntentIfNeeded(installedRootAuthority: auth); return
        }
    }

    func startSharedWorkspaceWatcher(root: URL) {
        let ctx = workspaceRootContext; let box = WorkspaceEventWatcherBox()
        let watcher = WorkspaceEventWatcher(rootURL: root) { [weak ctx, box, root] in
            Task { @MainActor [weak ctx] in
                guard let ctx, let facade = ctx.facades.first else { return }
                let watcher = box.watcher
                let dropReason: String? =
                    if watcher !== ctx.workspaceWatcher {
                        "replaced"
                    } else if watcher == nil || watcher?.isStopped == true {
                        "stopped"
                    } else if facade.workspaceRootURL?.matchesPath(root) != true {
                        "rootChanged"
                    } else {
                        nil
                    }
                let hopLine: UInt = #line
                facade.traceWorkspaceWatcherDelivery(
                    dropReason: dropReason,
                    watcher: watcher,
                    fileID: #fileID,
                    line: hopLine
                )
                guard dropReason == nil else { return }
                facade.refreshWorkspaceAfterFileSystemChange(fileID: #fileID, line: hopLine)
            }
        }
        box.watcher = watcher; workspaceRootContext.workspaceWatcher = watcher; watcher.start()
    }

    func validateWorkspaceRootInstallation(url: URL, sharing: WorkspaceRootContext?) throws {
        for ctx in registry.activeWorkspaceRoots where ctx !== sharing {
            guard let auth = ctx.registrationAuthority,
                  let other = ctx.facades.first(where: { $0 !== self }) else { continue }
            if Self.isDescendant(url, of: auth.canonicalRootURL) || Self.isDescendant(auth.canonicalRootURL, of: url) {
                throw WorkspaceRootOpenConflict(
                    message: "This folder overlaps a workspace open in another window.",
                    target: .init(window: other.windowState)
                )
            }
        }
        for window in registry.connectedWindows where window !== windowState {
            let sessions = [window.shownSession] + registry.editorBindingInstallations.compactMap { inst, session in
                registry.editorInstallationWindows[inst]?.window === window ? session : nil
            }
            for session in sessions {
                guard let file = retainedManagedSessionLocation(for: session)?.fileURL ?? session.fileURL,
                      Self.isDescendant(file, of: url)
                else { continue }
                if let sharedRoot = sharing?.registrationAuthority?.canonicalRootURL, Self.isDescendant(
                    file,
                    of: sharedRoot
                ) {
                    continue
                }
                if let installedRoot = window.workspaceRootURL, Self.isDescendant(file, of: installedRoot) { continue }
                throw WorkspaceRootOpenConflict(
                    message: "This folder contains a file open independently in another window.",
                    target: .init(window: window)
                )
            }
        }
    }

    func isCoveredByWorkspaceClosure(_ session: DocumentSession) -> Bool {
        isOwnedByClosingWindow(session) || sessionBelongsToClosingRoot(session)
    }

    func isOwnedByClosingWindow(_ session: DocumentSession) -> Bool {
        session === shownSession || registry.editorBindingInstallations.contains {
            $0.value === session && registry.editorInstallationWindows[$0.key]?.window === windowState
        }
    }

    func sessionBelongsToClosingRoot(_ session: DocumentSession) -> Bool {
        guard let auth = workspaceRootContext.workspaceSearchRootAuthority else { return false }
        if retainedManagedSessionLocation(for: session)?.rootAuthority == auth { return true }
        if case let .proven(proof)? = registry[session].unanchoredOwnershipProof,
           proof.installedWorkspaceLocation?.rootAuthority == auth
        { return true }
        return false
    }

    func nextWorkspaceMutationRecoveryBlockingClosure() -> WorkspaceMutationRecoveryContext? {
        let auth = workspaceRootContext.workspaceSearchRootAuthority
        return registry.mutationRecoveries.values.filter { rec in
            if case .unavailable = rec { return true }
            if let auth, rec.retainedCandidateLocations.contains(where: { $0.rootAuthority == auth }) { return true }
            return rec.remainingSessions.contains { isCoveredByWorkspaceClosure($0) }
        }.min {
            $0.sourceURL.absoluteString == $1.sourceURL.absoluteString
                ? $0.id.uuidString < $1.id.uuidString : $0.sourceURL.absoluteString < $1.sourceURL.absoluteString
        }
    }

    func pruneMetadataAfterRootRelease(releasing releasedSessions: [DocumentSession]) {
        let releasedIDs = Set(releasedSessions.map(ObjectIdentifier.init))
        var retained = registry.sessions(from: [
            .warmCache, .retired, .editorBindings, .editorInstallations, .mutationRecovery, .fileBackedWindowDocuments,
        ]).filter { !releasedIDs.contains(ObjectIdentifier($0)) }
        retained += registry.sessions(from: [.retired, .mutationRecovery, .fileBackedWindowDocuments])
        retained += registry.sessions(from: [.warmCache, .editorBindings, .editorInstallations, .mutationRecovery])
            .filter { registry[$0].hasIndeterminateMutation }
        var seen: Set<ObjectIdentifier> = []
        retained = retained.filter { seen.insert(ObjectIdentifier($0)).inserted }
        registry.pruneRetainedState(
            keepingURLs: Set(retained.compactMap(sessionStateURL(for:))),
            keepingSessions: Set(retained.map(ObjectIdentifier.init))
        )
    }

    func retainWorkspaceAuthority(_ owner: RetiredWorkspaceAuthorityOwner, for session: DocumentSession) {
        guard !registry[session].retainedAuthorityOwners.contains(where: { $0 === owner }) else { return }
        owner.retain(session); registry[session].retainedAuthorityOwners.append(owner)
    }

    func releaseRetainedWorkspaceAuthorityIfUnreferenced(for session: DocumentSession) {
        let rec = registry[session]
        guard !rec.retainedAuthorityOwners.isEmpty, !registry.contains(session, in: RegistrySessionSource.allManaged),
              !registry.pendingEditorSourceInstallations.values.contains(where: { $0 === session }),
              rec.externalDiskInspectionTask == nil, rec.externalReloadTask == nil,
              rec.pendingExternalReloadApplication == nil, rec.indeterminateWrite == nil,
              !rec.hasIndeterminateMutation, !rec.hasMutationWriteFence
        else { return }
        let owners = rec.retainedAuthorityOwners; registry[session].retainedAuthorityOwners = []
        for owner in owners {
            owner.release(session)
        }
    }

    func removeRetainedRootScopeRegistrationIfUnreferenced(for session: DocumentSession) {
        let rec = registry[session]
        guard !rec.retainedAuthorityOwners.isEmpty, rec.bindingID != nil,
              !registry.isShownByAnyWindow(session), !registry.isWarmSession(session), !isRetiredEditorSession(session),
              !registry.editorBindingInstallations.values.contains(where: { $0 === session }),
              !registry.pendingEditorSourceInstallations.values.contains(where: { $0 === session })
        else { return }
        removeEditorDocumentBindingRegistration(for: session)
    }
}
