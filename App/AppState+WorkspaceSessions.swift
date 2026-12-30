import EditorKit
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

@MainActor extension AppDocumentRegistry {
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
            guard let ctx else { return }; let peers = ctx.facades
            if peers.isEmpty { self?.noteExportHTMLContextChange(reason) } else {
                peers.forEach { $0.noteExportHTMLContextChange(reason) }
            }
        }
    }

    func validateWorkspaceRootInstallation(url: URL, sharing: WorkspaceRootContext?) throws {
        for ctx in registry.activeWorkspaceRoots where ctx !== sharing {
            guard let auth = ctx.registrationAuthority,
                  let other = ctx.facades.first(where: { $0 !== self }) else { continue }
            if Self.isDescendant(url, of: auth.canonicalRootURL) || Self.isDescendant(auth.canonicalRootURL, of: url) {
                throw WorkspaceRootOpenConflict(message: "This folder overlaps a workspace open in another window.",
                                                target: .init(window: other.windowState))
            }
        }
        for win in registry.connectedWindows where win !== windowState {
            let sessions = [win.shownSession] + registry.editorBindingInstallations.compactMap { inst, ses in
                registry.editorInstallationWindows[inst]?.window === win ? ses : nil
            }
            for ses in sessions {
                guard let file = retainedManagedSessionLocation(for: ses)?.fileURL ?? ses.fileURL,
                      Self.isDescendant(file, of: url) else { continue }
                if let shared = sharing?.registrationAuthority?.canonicalRootURL,
                   Self.isDescendant(file, of: shared) { continue }
                if let inst = win.workspaceRootURL, Self.isDescendant(file, of: inst) { continue }
                throw WorkspaceRootOpenConflict(
                    message: "This folder contains a file open independently in another window.",
                    target: .init(window: win)
                )
            }
        }
    }

    func isOwnedByClosingWindow(_ session: DocumentSession) -> Bool {
        session === shownSession || registry.editorBindingInstallations.contains {
            $0.value === session && registry.editorInstallationWindows[$0.key]?.window === windowState
        }
    }

    func sessionBelongsToClosingRoot(_ session: DocumentSession) -> Bool {
        guard let auth = workspaceRootContext.workspaceSearchRootAuthority else { return false }
        return retainedManagedSessionLocation(for: session)?.rootAuthority == auth
            || retainedWorkspaceFileLocation(for: session)?.rootAuthority == auth
    }

    func pruneMetadataAfterRootRelease(releasing releasedSessions: [DocumentSession]) {
        let releasedIDs = Set(releasedSessions.map(ObjectIdentifier.init))
        var retained = registry.sessions(from: RegistrySessionSource.allManaged)
            .filter { !releasedIDs.contains(ObjectIdentifier($0)) }
        retained += registry.sessions(from: [.retired, .mutationRecovery, .fileBackedWindowDocuments])
        retained += registry.sessions(from: [.warmCache, .editorBindings, .editorInstallations, .mutationRecovery])
            .filter { registry[$0].hasIndeterminateMutation }
        var seen: Set<ObjectIdentifier> = []
        retained = retained.filter { seen.insert(ObjectIdentifier($0)).inserted }
        registry.pruneRetainedState(keepingURLs: Set(retained.compactMap(sessionStateURL(for:))),
                                    keepingSessions: Set(retained.map(ObjectIdentifier.init)))
    }

    func releaseRetainedWorkspaceAuthorityIfUnreferenced(for session: DocumentSession) {
        let rec = registry[session]
        guard !rec.retainedAuthorityOwners.isEmpty, !registry.contains(session, in: RegistrySessionSource.allManaged),
              !registry.pendingEditorSourceInstallations.values.contains(where: { $0 === session }),
              rec.externalDiskInspectionTask == nil, rec.externalReloadTask == nil,
              rec.pendingExternalReloadApplication == nil, rec.indeterminateWrite == nil,
              !rec.hasIndeterminateMutation, !rec.hasMutationWriteFence else { return }
        let owners = rec.retainedAuthorityOwners; registry[session].retainedAuthorityOwners = []
        owners.forEach { $0.release(session) }
    }

    func synchronizeWorkspaceTreeSelection(for session: DocumentSession, revealingAncestors: Bool = false) {
        guard let rootAuthority = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration,
              let location = retainedManagedSessionLocation(for: session), location.rootAuthority == rootAuthority,
              var tree = workspaceTree
        else { return }
        guard let node = firstNode(
            in: tree.root, canonicalRelativePath: location.relativePath, rootURL: rootAuthority.originalRootURL
        ) else {
            if revealingAncestors { tree.selectNode(id: nil); workspaceTree = tree }
            return
        }
        tree.selectNode(id: node.id)
        if revealingAncestors {
            var ancestorPath = ""
            for component in node.relativePath.split(separator: "/").dropLast() {
                ancestorPath = ancestorPath.isEmpty ? String(component) : "\(ancestorPath)/\(component)"
                if let anc = firstNode(in: tree.root, relativePath: ancestorPath) { tree.setExpanded(true, for: anc.id)
                }
            }
            windowState.workspaceTreeRevealRequest &+= 1
        }
        workspaceTree = tree
    }

    func beginEditorDocumentSessionRetirement(
        canonicalURL: URL, session: DocumentSession, installations: Set<EditorDocumentBindingInstallation>,
        securityScopedAuthorityOwner: RetiredWorkspaceAuthorityOwner?
    ) {
        let shouldRestart = registry[session].externalDiskInspectionTask != nil
        let bindingIDs = Set(installations.map(\.bindingID)); var retirement: RetiredEditorDocumentSession
        if let existing = registry[canonicalURL].retiredSession {
            guard existing.session === session else {
                assertionFailure("Duplicate active/retired session ownership for \(canonicalURL.path)"); return
            }
            retirement = existing
            retirement.bindingIDs.formUnion(bindingIDs); retirement.awaitingInstallations.formUnion(installations)
        } else {
            retirement = .init(canonicalURL: canonicalURL, session: session, bindingIDs: bindingIDs,
                               awaitingInstallations: installations, securityScopedAuthorityOwners: [])
        }
        if let owner = securityScopedAuthorityOwner,
           !retirement.securityScopedAuthorityOwners.contains(where: { $0 === owner })
        { owner.retain(session); retirement.securityScopedAuthorityOwners.append(owner) }
        registry[canonicalURL].retiredSession = retirement; _ = advanceSessionLifecycle(for: session)
        if shouldRestart || registry[canonicalURL].deferredExternalResolution != nil {
            handleExternalChange(for: session, advancingDiskEvent: false)
        }
        moveCurrentAutosaveToBackground(for: session)
    }

    func discardRetiredEditorDocumentSession(_ session: DocumentSession, canonicalURL: URL) {
        guard !registry[session].hasIndeterminateMutation else { cancelAutosave(for: session); return }
        if let ret = registry[canonicalURL].retiredSession, ret.session === session {
            registry[canonicalURL].retiredSession = nil
            ret.securityScopedAuthorityOwners.forEach { $0.release(session) }
        }
        for inst in registry.editorBindingInstallations.compactMap({ $0.value === session ? $0.key : nil }) {
            registry.pendingEditorSourceInstallations[inst] = nil; registry.editorBindingInstallations[inst] = nil
            registry.editorInstallationWindows[inst] = nil; supersededEditorWriterInstallations.remove(inst)
        }
        registry[session].writerInstallation = nil
        registry.set(\.deferredExternalResolution, nil, for: canonicalURL)
        registry[canonicalURL].externalResolutionIntentCapture = nil
        clearExternalChangeConflict(at: canonicalURL); registry.setDetached(false, for: canonicalURL)
        clearSessionTracking(for: session, removesBinding: true, clearMutation: true)
    }

    func firstUnretirableExternalConflict(
        excluding retiredSessions: Set<ObjectIdentifier>, among candidates: [DocumentSession]? = nil
    ) -> URL? {
        let pool = candidates ?? registry.sessions(from: [.warmCache, .fileBackedWindowDocuments])
        return pool.filter { !retiredSessions.contains(ObjectIdentifier($0)) }.compactMap { session -> URL? in
            guard session.isDirty, let url = sessionStateURL(for: session), registry[url].hasExternalConflict else {
                return nil
            }
            return url
        }.min { $0.absoluteString < $1.absoluteString }
    }

    func retiredSessionMatch(
        for canonicalURL: URL, matching candidateLocation: FSLocation
    ) -> (key: URL, retirement: RetiredEditorDocumentSession)? {
        let matches = registry.table.urls.compactMap { key, rec -> (URL, RetiredEditorDocumentSession)? in
            guard let ret = rec.retiredSession, retainedManagedSessionLocation(for: ret.session) == candidateLocation,
                  sessionStateURL(for: ret.session)?.matchesPath(canonicalURL) == true else { return nil }
            return (key, ret)
        }
        return matches.count == 1 ? matches[0] : nil
    }

    func hasStatefulRetainedAuthorityCollision(
        at canonicalURL: URL, candidateLocation: FSLocation, excludingRecoveryID: UUID? = nil
    ) -> Bool {
        if isWorkspaceMutationRecoveryCandidate(candidateLocation, excludingRecoveryID: excludingRecoveryID) {
            return true
        }
        let urlRec = registry[canonicalURL], hasURLState = urlRec.hasExternalConflict || urlRec.isDetached
        var foundOwner = false
        for session in registry.sessions(from: RegistrySessionSource.allManaged)
            where sessionStateURL(for: session)?.matchesPath(canonicalURL) == true
        {
            if hasURLState { foundOwner = true }
            let rec = registry[session]
            guard hasURLState || rec.indeterminateWrite != nil || rec.indeterminateWriteContext != nil
                || rec.hasIndeterminateMutation else { continue }
            if rec.hasIndeterminateMutation || retainedManagedSessionLocation(for: session) != candidateLocation {
                return true
            }
        }
        return hasURLState && !foundOwner
    }

    func retainedManagedSessionLocation(for session: DocumentSession) -> FSLocation? {
        if let loc = retainedAnchoredSessionLocation(for: session) { return loc }
        if case let .proven(proof)? = registry[session].unanchoredOwnershipProof { return proof.location }
        return nil
    }

    func hasConflictingPhysicalSessionOwnership(
        _ expectedIdentity: WorkspaceFileSystemIdentity, excluding candidateSession: DocumentSession
    ) -> Bool {
        let sessions = registry.sessions(from: [
            .warmCache, .retired, .editorBindings, .editorInstallations, .fileBackedWindowDocuments,
        ])
        return sessions.contains { session in
            guard session !== candidateSession else { return false }
            let rec = registry[session]
            if rec.anchoredFileBinding?.identity == expectedIdentity { return true }
            if case let .proven(proof)? = rec.unanchoredOwnershipProof { return proof.identity == expectedIdentity }
            return false
        }
    }

    func handleSessionEvictions(_ evictions: [WorkspaceSessionEviction]) {
        var pending = evictions, idx = 0, retainedURLs: Set<URL> = []
        while idx < pending.count {
            let eviction = pending[idx]; idx += 1
            guard let session = registry.warmSession(at: eviction.url) else { continue }
            if finishSessionEviction(eviction, session: session) { continue }
            retainedURLs.insert(eviction.url); let order = registry.sessionPolicy.warmURLsInLeastRecentOrder
            var rebuilt = WorkspaceSessionLRUPolicy(limit: registry.sessionPolicy.limit)
            let allURLs = Set(order).union([eviction.url])
            _ = rebuilt.access(eviction.url, isDirty: session.isDirty, protectedURLs: allURLs, installedURLs: [])
            for url in order {
                _ = rebuilt.access(url, isDirty: registry.sessionPolicy.dirtyState(for: url) ?? false,
                                   protectedURLs: allURLs, installedURLs: [])
            }
            registry.sessionPolicy = rebuilt
            pending.append(contentsOf: registry.sessionPolicy.trim(
                protectedURLs: protectedSessionURLs().union(retainedURLs), installedURLs: installedSessionURLs()
            ))
        }
    }

    func reconcileSessionPolicyAfterEditorLeaseChange() {
        handleSessionEvictions(registry.sessionPolicy.trim(protectedURLs: protectedSessionURLs(),
                                                           installedURLs: installedSessionURLs()))
    }

    func installedSessionURLs() -> Set<URL> {
        Set(registry.sessions(from: [.editorInstallations, .windowDocuments]).compactMap(sessionStateURL(for:)))
    }

    func protectedSessionURLs() -> Set<URL> {
        var urls = Set(registry.table.urls.compactMap { url, rec in
            (rec.retiredSession != nil || rec.hasExternalConflict || rec.isDetached) ? url : nil
        })
        for rec in registry.table.sessions.values where rec.indeterminateWrite != nil {
            if let ctx = rec.indeterminateWriteContext { urls.insert(ctx.location.fileURL) }
        }
        let managed = registry.sessions(from: [
            .warmCache, .retired, .editorBindings, .editorInstallations, .fileBackedWindowDocuments,
        ])
        for session in managed {
            let rec = registry[session]
            if rec.hasIndeterminateMutation || rec.hasMutationWriteFence || rec.externalReloadTask != nil
                || rec.pendingExternalReloadApplication != nil || rec.isSaveAsPanelOpen,
               let stateURL = sessionStateURL(for: session) { urls.insert(stateURL) }
        }
        return urls
    }

    func firstNode(in node: WorkspaceFileNode, canonicalRelativePath: String, rootURL: URL) -> WorkspaceFileNode? {
        firstNode(in: node, relativePath: canonicalRelativePath) ?? firstNodeResolvingAlias(
            in: node, canonicalRelativePath: canonicalRelativePath,
            foldedTarget: canonicalRelativePath.precomposedStringWithCanonicalMapping.lowercased(), rootURL: rootURL
        )
    }

    func firstNode(in node: WorkspaceFileNode, relativePath: String) -> WorkspaceFileNode? {
        if ExactSourceText.matches(node.relativePath, relativePath) { return node }
        for child in node.children {
            if let match = firstNode(in: child, relativePath: relativePath) { return match }
        }
        return nil
    }

    func firstEditableNode(in node: WorkspaceFileNode) -> WorkspaceFileNode? {
        if node.isEditableMarkdown { return node }
        for child in node.children {
            if let match = firstEditableNode(in: child) { return match }
        }
        return nil
    }

    @discardableResult
    func advanceSessionLifecycle(for session: DocumentSession) -> UInt64 {
        precondition(registry[session].lifecycleGeneration < .max, "Session lifecycle generation exhausted")
        registry[session].lifecycleGeneration += 1; return registry[session].lifecycleGeneration
    }

    func currentSessionLifecycleGeneration(for session: DocumentSession) -> UInt64 {
        registry[session].lifecycleGeneration
    }

    private func finishSessionEviction(_ eviction: WorkspaceSessionEviction, session: DocumentSession) -> Bool {
        let rec = registry[session]
        guard !protectedSessionURLs().contains(eviction.url), !installedSessionURLs().contains(eviction.url),
              rec.indeterminateWrite == nil, !rec.hasIndeterminateMutation, !rec.hasMutationWriteFence
        else { return false }
        if eviction.requiresSave || session.isDirty {
            guard presentError(title: "Could Not Save Warm File", { try save(session: session) }) else { return false }
        }
        guard !session.isDirty else { return false }
        let isRetired = isRetiredEditorSession(session)
        clearSessionTracking(for: session, removesBinding: !isRetired, clearMutation: true,
                             cancelsDiskInspection: false)
        registry[session].externalDiskEventGeneration = 0; registry.setWarmSession(nil, at: eviction.url)
        if !isRetired {
            registry[eviction.url].lastKnownDiskHash = nil; registry[eviction.url].lastKnownDiskModificationDate = nil
        }
        releaseRetainedWorkspaceAuthorityIfUnreferenced(for: session); return true
    }

    private func firstNodeResolvingAlias(
        in node: WorkspaceFileNode, canonicalRelativePath: String, foldedTarget: String, rootURL: URL
    ) -> WorkspaceFileNode? {
        if node.isEditableMarkdown,
           node.relativePath.precomposedStringWithCanonicalMapping.lowercased() == foldedTarget,
           let nodeURL = try? WorkspaceRootContainment.containedURL(rootURL: rootURL, relativePath: node.relativePath),
           let nodePath = try? WorkspaceRootContainment.relativePath(for: nodeURL, rootURL: rootURL),
           ExactSourceText.matches(nodePath, canonicalRelativePath) { return node }
        for child in node.children {
            if let match = firstNodeResolvingAlias(in: child, canonicalRelativePath: canonicalRelativePath,
                                                   foldedTarget: foldedTarget, rootURL: rootURL) { return match }
        }
        return nil
    }
}
