import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func canonicalSessionURL(for url: URL) throws -> URL {
        guard let workspaceRootURL else { return url }
        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        _ = try WorkspaceRootContainment.relativePath(for: resolvedURL, rootURL: workspaceRootURL)
        return resolvedURL
    }

    func synchronizeWorkspaceTreeSelection(for session: DocumentSession, revealingAncestors: Bool = false) {
        guard let rootAuthority = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration,
              let location = retainedManagedSessionLocation(for: session), location.rootAuthority == rootAuthority,
              var tree = workspaceTree
        else { return }
        guard let node = firstNode(
            in: tree.root, canonicalRelativePath: location.relativePath, rootURL: rootAuthority.originalRootURL
        ) else { if revealingAncestors { tree.selectNode(id: nil); workspaceTree = tree }; return }
        tree.selectNode(id: node.id)
        if revealingAncestors {
            var ancestorPath = ""
            for component in node.relativePath.split(separator: "/").dropLast() {
                ancestorPath = ancestorPath.isEmpty ? String(component) : "\(ancestorPath)/\(component)"
                if let ancestor = firstNode(in: tree.root, relativePath: ancestorPath) {
                    tree.setExpanded(true, for: ancestor.id)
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
        let bindingIDs = Set(installations.map(\.bindingID))
        var retirement: RetiredEditorDocumentSession
        if let existing = registry[canonicalURL].retiredSession {
            guard existing.session === session else {
                assertionFailure("Duplicate active/retired session ownership for \(canonicalURL.path)"); return
            }
            retirement = existing
            retirement.bindingIDs.formUnion(bindingIDs); retirement.awaitingInstallations.formUnion(installations)
        } else {
            retirement = .init(
                canonicalURL: canonicalURL, session: session, bindingIDs: bindingIDs,
                awaitingInstallations: installations, securityScopedAuthorityOwners: []
            )
        }
        if let owner = securityScopedAuthorityOwner,
           !retirement.securityScopedAuthorityOwners.contains(where: { $0 === owner })
        { owner.retain(session); retirement.securityScopedAuthorityOwners.append(owner) }
        registry[canonicalURL].retiredSession = retirement
        _ = advanceSessionLifecycle(for: session)
        if shouldRestart || registry[canonicalURL].deferredExternalResolution != nil {
            handleExternalChange(for: session, advancingDiskEvent: false)
        }
        moveCurrentAutosaveToBackground(for: session)
    }

    func retiredEditorDocumentSession(for canonicalURL: URL) -> RetiredEditorDocumentSession? {
        registry[canonicalURL].retiredSession
    }

    func validateCanonicalSessionOwnership(at canonicalURL: URL, cachedSession: DocumentSession?) throws {
        guard let retirement = registry[canonicalURL].retiredSession else { return }
        if let cachedSession, cachedSession !== retirement.session {
            assertionFailure("Duplicate active and retired sessions share one physical URL")
            throw AppStateError.duplicateSessionOwnership(canonicalURL)
        }
        if registry.sessions(from: [.windowDocuments]).contains(where: {
            $0 !== retirement.session && sessionStateURL(for: $0)?.matchesPath(canonicalURL) == true
        }) {
            assertionFailure("Current and retired sessions share one physical URL")
            throw AppStateError.duplicateSessionOwnership(canonicalURL)
        }
    }

    func discardRetiredEditorDocumentSession(_ session: DocumentSession, canonicalURL: URL) {
        guard !registry[session].hasIndeterminateMutation else { cancelAutosave(for: session); return }
        if let ret = registry[canonicalURL].retiredSession, ret.session === session {
            registry[canonicalURL].retiredSession = nil
            for owner in ret.securityScopedAuthorityOwners {
                owner.release(session)
            }
        }
        for inst in registry.editorBindingInstallations.compactMap({ $0.value === session ? $0.key : nil }) {
            registry.pendingEditorSourceInstallations[inst] = nil; registry.editorBindingInstallations[inst] = nil
            registry.editorInstallationWindows[inst] = nil; supersededEditorWriterInstallations.remove(inst)
        }
        registry[session].writerInstallation = nil
        registry.setDeferredExternalResolution(nil, for: canonicalURL)
        registry[canonicalURL].externalResolutionIntentCapture = nil
        clearExternalChangeConflict(at: canonicalURL); registry.setDetached(false, for: canonicalURL)
        clearSessionTracking(for: session, removesBinding: true, clearMutation: true)
    }

    func firstUnretirableExternalConflict(
        excluding retiredSessions: Set<ObjectIdentifier>, among candidates: [DocumentSession]? = nil
    ) -> URL? {
        let pool = candidates ?? registry.sessions(from: [.warmCache, .fileBackedWindowDocuments])
        return pool.filter { !retiredSessions.contains(ObjectIdentifier($0)) }.compactMap { session -> URL? in
            guard session.isDirty, let url = sessionStateURL(for: session),
                  registry[url].pendingExternalText != nil || registry[url].pendingExternalFileVersion != nil
            else { return nil }
            return url
        }.sorted { $0.absoluteString < $1.absoluteString }.first
    }

    func retiredSessionMatch(
        for canonicalURL: URL, matching candidateLocation: FSLocation
    ) -> (key: URL, retirement: RetiredEditorDocumentSession)? {
        let matches = registry.table.urls.compactMap { key, rec -> (URL, RetiredEditorDocumentSession)? in
            guard let ret = rec.retiredSession, retainedManagedSessionLocation(for: ret.session) == candidateLocation,
                  sessionStateURL(for: ret.session)?.matchesPath(canonicalURL) == true
            else { return nil }
            return (key, ret)
        }
        return matches.count == 1 ? matches[0] : nil
    }

    func recoverRetiredSession(for canonicalURL: URL, matching candidateLocation: FSLocation) -> DocumentSession? {
        guard let match = retiredSessionMatch(for: canonicalURL, matching: candidateLocation) else { return nil }
        if match.1.awaitingInstallations.isEmpty {
            registry[match.0].retiredSession = nil
            for owner in match.1.securityScopedAuthorityOwners {
                owner.release(match.1.session)
            }
        }
        return match.1.session
    }

    func hasStatefulRetainedAuthorityCollision(
        at canonicalURL: URL, candidateLocation: FSLocation, excludingRecoveryID: UUID? = nil
    ) -> Bool {
        if isWorkspaceMutationRecoveryCandidate(candidateLocation, excludingRecoveryID: excludingRecoveryID) {
            return true
        }
        let urlRec = registry[canonicalURL]
        let hasURLState = urlRec.pendingExternalText != nil || urlRec.pendingExternalFileVersion != nil || urlRec
            .isDetached
        let sessions = registry.sessions(from: [
            .warmCache, .retired, .editorBindings, .editorInstallations, .mutationRecovery, .fileBackedWindowDocuments,
        ])
        var foundOwner = false
        for session in sessions where sessionStateURL(for: session)?.matchesPath(canonicalURL) == true {
            if hasURLState { foundOwner = true }
            let rec = registry[session]
            guard hasURLState || rec.indeterminateWrite != nil || rec.indeterminateWriteContext != nil
                || rec.hasIndeterminateMutation
            else { continue }
            if rec
                .hasIndeterminateMutation || retainedManagedSessionLocation(for: session) !=
                candidateLocation { return true }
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
            if case let .proven(proof)? = rec.unanchoredOwnershipProof,
               proof.identity == expectedIdentity { return true }
            return false
        }
    }

    func handleSessionEvictions(_ evictions: [WorkspaceSessionEviction]) {
        var (pending, idx, retainedURLs) = (evictions, 0, Set<URL>())
        while idx < pending.count {
            let eviction = pending[idx]; idx += 1
            guard let session = registry.warmSession(at: eviction.url) else { continue }
            if finishSessionEviction(eviction, session: session) { continue }
            retainedURLs.insert(eviction.url)
            let order = registry.sessionPolicy.warmURLsInLeastRecentOrder
            var rebuilt = WorkspaceSessionLRUPolicy(limit: registry.sessionPolicy.limit)
            let allURLs = Set(order).union([eviction.url])
            _ = rebuilt.access(eviction.url, isDirty: session.isDirty, protectedURLs: allURLs, installedURLs: [])
            for url in order {
                _ = rebuilt.access(
                    url, isDirty: registry.sessionPolicy.dirtyState(for: url) ?? false,
                    protectedURLs: allURLs, installedURLs: []
                )
            }
            registry.sessionPolicy = rebuilt
            pending.append(contentsOf: registry.sessionPolicy.trim(
                protectedURLs: protectedSessionURLs().union(retainedURLs), installedURLs: installedSessionURLs()
            ))
        }
    }

    func reconcileSessionPolicyAfterEditorLeaseChange() {
        handleSessionEvictions(registry.sessionPolicy.trim(
            protectedURLs: protectedSessionURLs(), installedURLs: installedSessionURLs()
        ))
    }

    func installedSessionURLs() -> Set<URL> {
        Set(registry.sessions(from: [.editorInstallations, .windowDocuments]).compactMap(sessionStateURL(for:)))
    }

    func protectedSessionURLs() -> Set<URL> {
        var urls = Set(registry.table.urls.compactMap { url, rec in
            (rec.retiredSession != nil || rec.pendingExternalText != nil
                || rec.pendingExternalFileVersion != nil || rec.isDetached) ? url : nil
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
               let stateURL = sessionStateURL(for: session)
            { urls.insert(stateURL) }
        }
        return urls
    }

    func nodeForCurrentDocument(in tree: WorkspaceFileTree) -> WorkspaceFileNode? {
        guard let loc = retainedManagedSessionLocation(for: shownSession),
              let auth = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration,
              loc.rootAuthority == auth
        else { return nil }
        return firstNode(in: tree.root, canonicalRelativePath: loc.relativePath, rootURL: auth.originalRootURL)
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
        clearSessionTracking(
            for: session, removesBinding: !isRetiredEditorSession(session),
            clearMutation: true, cancelsDiskInspection: false
        )
        registry[session].externalDiskEventGeneration = 0; registry.setWarmSession(nil, at: eviction.url)
        if !isRetiredEditorSession(session) {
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
           ExactSourceText.matches(nodePath, canonicalRelativePath)
        { return node }
        for child in node.children {
            if let match = firstNodeResolvingAlias(
                in: child, canonicalRelativePath: canonicalRelativePath, foldedTarget: foldedTarget, rootURL: rootURL
            ) { return match }
        }
        return nil
    }
}
