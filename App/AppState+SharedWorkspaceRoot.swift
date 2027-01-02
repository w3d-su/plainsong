import Foundation
import MarkdownCore
import WorkspaceKit

struct WorkspaceRootReference { weak var context: WorkspaceRootContext? }

struct WorkspaceRootOpenConflict: LocalizedError, @unchecked Sendable {
    let message: String
    let target: RegisteredWindowState
    var errorDescription: String? {
        message
    }
}

/// Assigned before start, then read on the watcher's queue and the main actor.
private final class WorkspaceEventWatcherBox: @unchecked Sendable {
    weak var watcher: WorkspaceEventWatcher?
}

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
        let facades = workspaceRootContext.facades
        return facades.isEmpty ? [self] : facades
    }

    func connectWorkspaceRootContext() {
        let context = workspaceRootContext
        context.attach(self)
        context.onExportHTMLContextChange = { [weak self, weak context] reason, _, _ in
            guard let context else { return }
            let peers = context.facades
            if peers.isEmpty { self?.noteExportHTMLContextChange(reason) } else { for peer in peers {
                peer.noteExportHTMLContextChange(reason)
            } }
        }
    }

    /// Identity proof reuses the first window's live grant and never starts another scope.
    func matchingWorkspaceRoot(for url: URL) -> WorkspaceRootContext? {
        registry.activeWorkspaceRoots.first { context in
            guard !context.facades.isEmpty, let authority = context.registrationAuthority else { return false }
            return (try? authority.proveSelectedSpellingNamesCapturedIdentity(selectedRootURL: url)) != nil
        }
    }

    /// Releasing a participant does not advance the shared generation or retire sessions.
    /// Those sessions remain managed by the surviving root and the registry.
    func detachSharedWorkspaceRoot() {
        workspaceRootContext.detach(self)
        windowState.completionWorkspaceTask?.cancel()
        windowState.completionWorkspaceTask = nil
        workspaceRootURL = nil
        workspaceTree = nil
        windowState.workspaceSearchRefreshIntent = nil
        windowState.completionWorkspace = .empty
        windowState.completionWorkspaceBaseCache = nil
        teardownWorkspaceSearch()
        notifyEditorFindWorkspaceDidClose()
        workspaceRootContext = WorkspaceRootContext()
        connectWorkspaceRootContext()
    }

    func installSharedWorkspaceTreeIfReady() {
        let context = workspaceRootContext
        guard let snapshot = context.workspaceSnapshot,
              context.workspaceInstalledCaptureGeneration == context.workspaceGeneration
        else {
            if context.workspaceSnapshot == nil, context.workspaceReloadTask == nil, let root = workspaceRootURL {
                scheduleWorkspaceReload(root: root, selectFirstIfNeeded: true, errorTitle: "Could Not Open Workspace")
            }
            return
        }
        workspaceTree = WorkspaceFileTree.reconcile(
            previous: workspaceTree, snapshot: snapshot, options: .init(showAllFiles: windowState.showAllFiles)
        )
        let generation = context.workspaceGeneration
        Task { @MainActor [weak self, weak context] in
            guard let self, let context else { return }
            do {
                try await reconcileSharedWorkspaceWindow(context: context, generation: generation)
            } catch is CancellationError {} catch {
                guard workspaceRootContext === context, workspaceRootURL != nil else { return }
                present(error, title: "Could Not Open Workspace")
            }
        }
    }

    /// Reconcile a participant's own filter, expansion, selection, document disposition,
    /// completion metadata, and search against the one installed root capture.
    func reconcileSharedWorkspaceWindow(context: WorkspaceRootContext, generation: UInt64) async throws {
        while true {
            guard workspaceRootContext === context, workspaceRootURL != nil,
                  context.workspaceGeneration == generation, context.workspaceInstalledCaptureGeneration == generation,
                  let snapshot = context.workspaceSnapshot, let authority = context.workspaceSearchRootAuthority
            else { throw CancellationError() }
            try Task.checkCancellation()
            let session = shownSession
            let state = workspaceReloadCurrentSessionState()
            let filter = windowState.showAllFiles
            let previousTree = workspaceTree
            var tree = WorkspaceFileTree.reconcile(
                previous: previousTree, snapshot: snapshot, options: .init(showAllFiles: filter)
            )
            let disposition = try await prepareWorkspaceReloadCurrentDocumentDisposition(
                tree: tree,
                rootAuthority: authority
            )
            guard workspaceRootContext === context, workspaceRootURL != nil, context.workspaceGeneration == generation
            else { throw CancellationError() }
            guard shownSession === session, workspaceReloadCurrentSessionState() == state,
                  windowState.showAllFiles == filter, workspaceTree == previousTree
            else { continue }
            switch disposition {
            case let .present(nodeID): tree.selectNode(id: nodeID)
            case let .missing(session, key):
                markSessionDetachedFromMissingFile(session, url: key)
                tree
                    .selectNode(id: nil)
            case .presentWithoutRow: tree.selectNode(id: nil)
            case .unrelated: break
            }
            workspaceTree = tree
            scheduleCompletionWorkspaceRefresh(workspaceGeneration: generation)
            resumePendingWorkspaceSearchFromUIIfNeeded()
            resumeWorkspaceSearchRefreshIntentIfNeeded(installedRootAuthority: authority)
            return
        }
    }

    func startSharedWorkspaceWatcher(root: URL) {
        let context = workspaceRootContext
        let box = WorkspaceEventWatcherBox()
        let watcher = WorkspaceEventWatcher(rootURL: root) { [weak context, box, root] in
            Task { @MainActor [weak context] in
                guard let context, let facade = context.facades.first else { return }
                let watcher = box.watcher
                let dropReason: String? = if watcher !== context.workspaceWatcher {
                    "replaced"
                } else if watcher == nil || watcher?.isStopped == true {
                    "stopped"
                } else if !(facade.workspaceRootURL.map { facade.exactFileURLSpellingMatches(
                    $0,
                    root
                ) } ?? false) {
                    "rootChanged"
                } else { nil }
                let watcherHopLine: UInt = #line
                facade.traceWorkspaceWatcherDelivery(
                    dropReason: dropReason, watcher: watcher, fileID: #fileID, line: watcherHopLine
                )
                guard dropReason == nil else { return }
                facade.refreshWorkspaceAfterFileSystemChange(fileID: #fileID, line: watcherHopLine)
            }
        }
        box.watcher = watcher
        workspaceRootContext.workspaceWatcher = watcher
        watcher.start()
    }

    /// Validate before touching the outgoing root. Same-root attachment is allowed;
    /// overlapping roots and another window's independent file require the Show action.
    func validateWorkspaceRootInstallation(url: URL, sharing: WorkspaceRootContext?) throws {
        for context in registry.activeWorkspaceRoots where context !== sharing {
            guard let authority = context.registrationAuthority,
                  let other = context.facades.first(where: { $0 !== self })
            else { continue }
            if Self.isDescendant(url, of: authority.canonicalRootURL) || Self.isDescendant(
                authority.canonicalRootURL,
                of: url
            ) {
                throw WorkspaceRootOpenConflict(
                    message: "This folder overlaps a workspace open in another window.",
                    target: RegisteredWindowState(window: other.windowState)
                )
            }
        }
        for window in registry.connectedWindows where window !== windowState {
            var sessions = [window.shownSession]
            sessions += registry.editorBindingInstallations.compactMap { installation, session in
                registry.editorInstallationWindows[installation]?.window === window ? session : nil
            }
            for session in sessions {
                guard let file = retainedManagedSessionLocation(for: session)?.fileURL ?? session.fileURL,
                      Self.isDescendant(file, of: url)
                else { continue }
                if let sharedRoot = sharing?.registrationAuthority?.canonicalRootURL, Self.isDescendant(
                    file,
                    of: sharedRoot
                ) { continue }
                if let installedRoot = window.workspaceRootURL, Self.isDescendant(file, of: installedRoot) { continue }
                throw WorkspaceRootOpenConflict(
                    message: "This folder contains a file open independently in another window.",
                    target: RegisteredWindowState(window: window)
                )
            }
        }
    }

    /// The closure preflights the closing window's own document and live installations,
    /// wherever they live, and every session the closing root's authority proves it owns,
    /// including sessions another window keeps.
    func isCoveredByWorkspaceClosure(_ session: DocumentSession) -> Bool {
        isOwnedByClosingWindow(session) || sessionBelongsToClosingRoot(session)
    }

    /// The document this window shows and any installation it still holds leave the window
    /// with the replacement, so the closure saves or retires them even outside the root.
    func isOwnedByClosingWindow(_ session: DocumentSession) -> Bool {
        if session === shownSession { return true }
        return registry.editorBindingInstallations.contains { installation, owner in
            owner === session && registry.editorInstallationWindows[installation]?.window === windowState
        }
    }

    /// Membership that the closing root's authority proves. Before the first scan installs
    /// that authority nothing is proven, so no session can take the root's grant.
    func sessionBelongsToClosingRoot(_ session: DocumentSession) -> Bool {
        guard let authority = workspaceRootContext.workspaceSearchRootAuthority else { return false }
        if retainedManagedSessionLocation(for: session)?.rootAuthority == authority { return true }
        if case let .proven(proof)? = registry.table[session: ObjectIdentifier(session)].unanchoredOwnershipProof,
           proof.installedWorkspaceLocation?.rootAuthority == authority
        { return true }
        return false
    }

    /// The first operation recovery this closure must not outrun, in
    /// `nextWorkspaceMutationRecovery()` order. A recovery fences the root its recorded
    /// locations name and the sessions it still holds, so another root's recovery stays with
    /// that root (W6 bullet 6). An unavailable record names no authority and still refuses
    /// every closure.
    func nextWorkspaceMutationRecoveryBlockingClosure() -> WorkspaceMutationRecoveryContext? {
        let authority = workspaceRootContext.workspaceSearchRootAuthority
        return registry.workspaceMutationRecoveries.values.filter { recovery in
            if case .unavailable = recovery { return true }
            if let authority,
               recovery.retainedCandidateLocations.contains(where: { $0.rootAuthority == authority }) { return true }
            return recovery.remainingSessions.contains { isCoveredByWorkspaceClosure($0) }
        }.min { lhs, rhs in
            lhs.sourceURL.absoluteString == rhs.sourceURL.absoluteString
                ? lhs.id.uuidString < rhs.id.uuidString
                : lhs.sourceURL.absoluteString < rhs.sourceURL.absoluteString
        }
    }

    /// Drops metadata for sessions this root released. Sessions outside the release set
    /// keep fences, bindings, proofs, quarantine, detached URLs, and external versions,
    /// including other roots and standalone warm sessions.
    func pruneMetadataAfterRootRelease(releasing releasedSessions: [DocumentSession]) {
        let releasedIDs = Set(releasedSessions.map(ObjectIdentifier.init))
        var retained = registry.sessions(from: [
            .warmCache, .retired, .editorBindings, .editorInstallations, .mutationRecovery, .fileBackedWindowDocuments,
        ]).filter { !releasedIDs.contains(ObjectIdentifier($0)) }
        // A blank document keeps its record too: without it, no window could prove that the document owns no file.
        retained += registry.sessions(from: [.retired, .mutationRecovery, .windowDocuments])
        retained += registry.sessions(from: [.warmCache, .editorBindings, .editorInstallations, .mutationRecovery])
            .filter { registry.table[session: ObjectIdentifier($0)].hasIndeterminateMutation }
        var seen: Set<ObjectIdentifier> = []
        retained = retained.filter { seen.insert(ObjectIdentifier($0)).inserted }
        let retainedURLs = Set(retained.compactMap(sessionStateURL(for:)))
        let retainedIDs = Set(retained.map(ObjectIdentifier.init))

        registry.pruneRetainedState(keepingURLs: retainedURLs, keepingSessions: retainedIDs)
    }

    /// A last-root release may leave a file installed in a different window. Preserve
    /// its grant independently from retirement, whose teardown must not stop that grant.
    func retainWorkspaceAuthority(_ owner: RetiredWorkspaceAuthorityOwner, for session: DocumentSession) {
        let id = ObjectIdentifier(session)
        guard !registry.table[session: id].retainedAuthorityOwners.contains(where: { $0 === owner }) else { return }
        owner.retain(session)
        registry.table[session: id].retainedAuthorityOwners.append(owner)
    }

    func releaseRetainedWorkspaceAuthorityIfUnreferenced(for session: DocumentSession) {
        let id = ObjectIdentifier(session)
        guard !registry.table[session: id].retainedAuthorityOwners.isEmpty,
              !registry.contains(session, in: [
                  .windowDocuments, .warmCache, .retired, .editorBindings, .editorInstallations, .mutationRecovery,
              ]),
              !registry.pendingEditorSourceInstallations.values.contains(where: { $0 === session }),
              registry.table[session: id].externalDiskInspectionTask == nil,
              registry.table[session: id].externalReloadTask == nil,
              registry.table[session: id].pendingExternalReloadApplication == nil,
              registry.table[session: id].indeterminateWrite == nil,
              !registry.table[session: id].hasIndeterminateMutation, !registry.table[session: id].hasMutationWriteFence
        else { return }
        let owners = registry.table[session: id].retainedAuthorityOwners
        registry.table[session: id].retainedAuthorityOwners = []
        for owner in owners {
            owner.release(session)
        }
    }

    /// The last revoke keeps a session's registration while another window still shows it.
    /// Once no window shows it and it is cold, not retired, and installed nowhere, that
    /// registration is the last reference on its retained root scope. Dropping it lets the
    /// scope stop, whichever of revoke and switch-away came last.
    func removeRetainedRootScopeRegistrationIfUnreferenced(for session: DocumentSession) {
        let id = ObjectIdentifier(session)
        guard !registry.table[session: id].retainedAuthorityOwners.isEmpty,
              registry.table[session: id].bindingID != nil,
              !registry.isShownByAnyWindow(session), !registry.isWarmSession(session), !isRetiredEditorSession(session),
              !registry.editorBindingInstallations.values.contains(where: { $0 === session }),
              !registry.pendingEditorSourceInstallations.values.contains(where: { $0 === session })
        else { return }
        removeEditorDocumentBindingRegistration(for: session)
    }
}
