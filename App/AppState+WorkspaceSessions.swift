import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func canonicalSessionURL(for url: URL) throws -> URL {
        guard workspaceRootURL != nil else { return url }
        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        if let workspaceRootURL { _ = try WorkspaceRootContainment.relativePath(
            for: resolvedURL,
            rootURL: workspaceRootURL
        ) }
        return resolvedURL
    }

    /// `revealingAncestors` also expands the folders above the row, as a sidebar click on it
    /// would have needed.
    func synchronizeWorkspaceTreeSelection(for session: DocumentSession, revealingAncestors: Bool = false) {
        guard let rootAuthority = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration,
              let location = retainedManagedSessionLocation(for: session),
              location.rootAuthority == rootAuthority,
              var tree = workspaceTree
        else { return }
        guard let node = firstNode(
            in: tree.root,
            canonicalRelativePath: location.relativePath,
            rootURL: rootAuthority.originalRootURL
        ) else {
            if revealingAncestors {
                tree.selectNode(id: nil)
                workspaceTree = tree
            }
            return
        }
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
        canonicalURL: URL, session: DocumentSession,
        installations: Set<EditorDocumentBindingInstallation>,
        securityScopedAuthorityOwner: RetiredWorkspaceAuthorityOwner?
    ) {
        let shouldRestart = registry.table[session: ObjectIdentifier(session)].externalDiskInspectionTask != nil
        let bindingIDs = Set(installations.map(\.bindingID))
        var retirement: RetiredEditorDocumentSession
        if let existing = registry.table[url: canonicalURL].retiredSession {
            guard existing.session === session else {
                assertionFailure("Duplicate active/retired session ownership for \(canonicalURL.path)")
                return
            }
            retirement = existing
            retirement.bindingIDs.formUnion(bindingIDs)
            retirement.awaitingInstallations.formUnion(installations)
        } else {
            retirement = RetiredEditorDocumentSession(
                canonicalURL: canonicalURL, session: session, bindingIDs: bindingIDs,
                awaitingInstallations: installations, securityScopedAuthorityOwners: []
            )
        }
        if let owner = securityScopedAuthorityOwner,
           !retirement.securityScopedAuthorityOwners.contains(where: { $0 === owner })
        {
            owner.retain(session)
            retirement.securityScopedAuthorityOwners.append(owner)
        }
        registry.table[url: canonicalURL].retiredSession = retirement
        _ = advanceSessionLifecycle(for: session)
        if shouldRestart || registry.table[url: canonicalURL].deferredExternalResolution != nil {
            handleExternalChange(for: session, advancingDiskEvent: false)
        }
        moveCurrentAutosaveToBackground(for: session)
    }

    func discardRetiredEditorDocumentSession(_ session: DocumentSession, canonicalURL: URL) {
        let id = ObjectIdentifier(session)
        guard !registry.table[session: id].hasIndeterminateMutation else {
            cancelAutosave(for: session)
            return
        }
        if let retirement = registry.table[url: canonicalURL].retiredSession, retirement.session === session {
            registry.table[url: canonicalURL].retiredSession = nil
            for owner in retirement.securityScopedAuthorityOwners {
                owner.release(session)
            }
        }
        for installation in registry.editorBindingInstallations.compactMap({ $0.value === session ? $0.key : nil }) {
            registry.pendingEditorSourceInstallations[installation] = nil
            registry.editorBindingInstallations[installation] = nil
            registry.editorInstallationWindows[installation] = nil
            supersededEditorWriterInstallations.remove(installation)
        }
        registry.table[session: id].writerInstallation = nil
        registry.cancelExternalDiskInspectionTask(for: id)
        registry.cancelExternalReloadTask(for: id)
        registry.setPendingExternalReloadApplication(nil, for: id)
        registry.setDeferredExternalResolution(nil, for: canonicalURL)
        registry.table[url: canonicalURL].externalResolutionIntentCapture = nil
        clearExternalChangeConflict(at: canonicalURL)
        registry.setDetached(false, for: canonicalURL)
        registry.table[session: id].anchoredFileBinding = nil
        registry.table[session: id].unanchoredOwnershipProof = nil
        discardEditorImageAssetDocumentAuthority(for: session)
        registry.setIndeterminateWrite(nil, for: id)
        registry.table[session: id].indeterminateWriteContext = nil
        registry.setIndeterminateMutation(false, for: id)
        removeEditorDocumentBindingRegistration(for: session)
    }

    func firstUnretirableExternalConflict(
        excluding retiredSessions: Set<ObjectIdentifier>, among candidates: [DocumentSession]? = nil
    ) -> URL? {
        let pool = candidates ?? registry.sessions(from: [.warmCache, .fileBackedWindowDocuments])
        return pool.filter { !retiredSessions.contains(ObjectIdentifier($0)) }.compactMap { session -> URL? in
            guard session.isDirty, let url = sessionStateURL(for: session),
                  registry.table[url: url].pendingExternalText != nil || registry.table[url: url]
                      .pendingExternalFileVersion != nil
            else { return nil }
            return url
        }.sorted { $0.absoluteString < $1.absoluteString }.first
    }

    /// The one retired session `recoverRetiredSession` would activate, without releasing it.
    func retiredSessionMatch(
        for canonicalURL: URL, matching candidateLocation: WorkspaceFileSystemLocation
    ) -> (key: URL, retirement: RetiredEditorDocumentSession)? {
        let matches = registry.table.urls.compactMap { key, record -> (
            URL,
            RetiredEditorDocumentSession
        )? in
            guard let retirement = record.retiredSession,
                  retainedManagedSessionLocation(for: retirement.session) == candidateLocation,
                  let retiredURL = sessionStateURL(for: retirement.session),
                  exactFileURLSpellingMatches(retiredURL, canonicalURL)
            else { return nil }
            return (key, retirement)
        }
        return matches.count == 1 ? matches[0] : nil
    }

    func recoverRetiredSession(
        for canonicalURL: URL, matching candidateLocation: WorkspaceFileSystemLocation
    ) -> DocumentSession? {
        guard let match = retiredSessionMatch(for: canonicalURL, matching: candidateLocation) else { return nil }
        // #85 releases a fully ended standalone retirement at activation. WS3B's
        // multi-window extension keeps the record only while exact installations
        // are still live, so their late commits and revocations remain authorized.
        if match.1.awaitingInstallations.isEmpty {
            registry.table[url: match.0].retiredSession = nil
            for owner in match.1.securityScopedAuthorityOwners {
                owner.release(match.1.session)
            }
        }
        return match.1.session
    }

    func hasStatefulRetainedAuthorityCollision(
        at canonicalURL: URL, candidateLocation: WorkspaceFileSystemLocation, excludingRecoveryID: UUID? = nil,
        retaining: (DocumentSession) -> Bool = { _ in true }
    ) -> Bool {
        if isWorkspaceMutationRecoveryCandidate(candidateLocation, excludingRecoveryID: excludingRecoveryID) {
            return true
        }
        let hasURLState = registry.table[url: canonicalURL].pendingExternalText != nil
            || registry.table[url: canonicalURL].pendingExternalFileVersion != nil || registry.table[url: canonicalURL]
            .isDetached
        let sessions = registry.sessions(from: [
            .warmCache, .retired, .editorBindings, .editorInstallations, .mutationRecovery, .fileBackedWindowDocuments,
        ])
        var foundOwner = false
        for session in sessions {
            let id = ObjectIdentifier(session)
            guard let stateURL = sessionStateURL(for: session),
                  exactFileURLSpellingMatches(stateURL, canonicalURL) else { continue }
            if hasURLState { foundOwner = true }
            let hasSessionState = hasURLState || registry.table[session: id].indeterminateWrite != nil
                || registry.table[session: id].indeterminateWriteContext != nil || registry.table[session: id]
                .hasIndeterminateMutation
            // A closing root prunes the state of a released owner. Count that owner above
            // so we still distinguish it from a fence with no provable owner at all.
            guard hasSessionState, retaining(session) else { continue }
            if registry.table[session: id].hasIndeterminateMutation { return true }
            guard let retained = retainedManagedSessionLocation(for: session),
                  retained == candidateLocation else { return true }
        }
        return hasURLState && !foundOwner
    }

    /// The only authority location eligible to identify an already-managed session. This never
    /// reconstructs a location from the mutable display URL: a cache/retirement hit without a
    /// retained proof must fail closed rather than bind a replacement namespace.
    func retainedManagedSessionLocation(for session: DocumentSession) -> WorkspaceFileSystemLocation? {
        if let location = retainedAnchoredSessionLocation(for: session) { return location }
        if case let .proven(proof)? = registry.table[session: ObjectIdentifier(session)].unanchoredOwnershipProof {
            return proof.location
        }
        return nil
    }

    func hasConflictingPhysicalSessionOwnership(
        _ expectedIdentity: WorkspaceFileSystemIdentity, excluding candidateSession: DocumentSession
    ) -> Bool {
        fileOwnershipCandidates.contains { $0 !== candidateSession && owns($0, identity: expectedIdentity) }
    }

    /// Sessions with unsaved text for a file that is about to be opened as `location`, through
    /// another folder than theirs. Their editors can still be live.
    func unsavedSessions(
        ofFileAt location: WorkspaceFileSystemLocation, identity: WorkspaceFileSystemIdentity
    ) -> [DocumentSession] {
        fileOwnershipCandidates.filter { session in
            guard session.isDirty || hasPendingEditorSource(for: session),
                  retainedManagedSessionLocation(for: session) != location
            else { return false }
            // The path as well: another app may have replaced the file since it was read.
            return owns(session, identity: identity)
                || sessionStateURL(for: session).map { exactFileURLSpellingMatches($0, location.fileURL) } == true
        }
    }

    /// Retirements that hold the file at `location`, by path or by identity. The identity finds
    /// one under another spelling of the name or through a hard link.
    func retirementURLs(
        ofFileAt location: WorkspaceFileSystemLocation, identity: WorkspaceFileSystemIdentity
    ) -> [URL] {
        registry.table.urls.compactMap { url, record in
            guard let session = record.retiredSession?.session else { return nil }
            return exactFileURLSpellingMatches(url, location.fileURL) || owns(session, identity: identity) ? url : nil
        }
    }

    private var fileOwnershipCandidates: [DocumentSession] {
        registry.sessions(from: [
            .warmCache, .retired, .editorBindings, .editorInstallations, .fileBackedWindowDocuments,
        ])
    }

    private func owns(_ session: DocumentSession, identity: WorkspaceFileSystemIdentity) -> Bool {
        let record = registry.table[session: ObjectIdentifier(session)]
        if record.anchoredFileBinding?.identity == identity { return true }
        if case let .proven(proof)? = record.unanchoredOwnershipProof { return proof.identity == identity }
        return false
    }

    func handleSessionEvictions(_ evictions: [WorkspaceSessionEviction]) {
        var pending = evictions
        var idx = 0
        var retainedURLs: Set<URL> = []
        while idx < pending.count {
            let eviction = pending[idx]
            idx += 1
            guard let session = registry.warmSession(at: eviction.url) else { continue }
            if finishSessionEviction(eviction, session: session) { continue }
            // A failed or fenced candidate stays protected for this entire pass.
            // If every candidate fails, retain the over-limit cache until a later pass.
            retainedURLs.insert(eviction.url)
            let order = registry.sessionPolicy.warmURLsInLeastRecentOrder
            var rebuilt = WorkspaceSessionLRUPolicy(limit: registry.sessionPolicy.limit)
            let allURLs = Set(order).union([eviction.url])
            _ = rebuilt.access(eviction.url, isDirty: session.isDirty, protectedURLs: allURLs, installedURLs: [])
            for url in order {
                _ = rebuilt.access(
                    url,
                    isDirty: registry.sessionPolicy.dirtyState(for: url) ?? false,
                    protectedURLs: allURLs,
                    installedURLs: []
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
            protectedURLs: protectedSessionURLs(),
            installedURLs: installedSessionURLs()
        ))
    }

    /// Editor-binding installations, plus every connected window's shown session.
    /// These stay warm without consuming the eight-session capacity.
    func installedSessionURLs() -> Set<URL> {
        Set(registry.sessions(from: [.editorInstallations, .windowDocuments]).compactMap(sessionStateURL(for:)))
    }

    func protectedSessionURLs() -> Set<URL> {
        var urls: Set<URL> = []
        for (url, record) in registry.table.urls
            where record.retiredSession != nil || record.pendingExternalText != nil
            || record.pendingExternalFileVersion != nil || record.isDetached
        {
            urls.insert(url)
        }
        for record in registry.table.sessions.values where record.indeterminateWrite != nil {
            if let ctx = record.indeterminateWriteContext { urls.insert(ctx.location.fileURL) }
        }
        let managed = registry.sessions(from: [
            .warmCache, .retired, .editorBindings, .editorInstallations, .fileBackedWindowDocuments,
        ])
        for session in managed {
            let record = registry.table[session: ObjectIdentifier(session)]
            guard record.hasIndeterminateMutation || record.hasMutationWriteFence || record.externalReloadTask != nil
                || record.pendingExternalReloadApplication != nil || record.isSaveAsPanelOpen,
                let stateURL = sessionStateURL(for: session)
            else { continue }
            urls.insert(stateURL)
        }
        return urls
    }

    func firstNode(in node: WorkspaceFileNode, canonicalRelativePath: String, rootURL: URL) -> WorkspaceFileNode? {
        firstNode(in: node, relativePath: canonicalRelativePath)
            ?? firstNodeResolvingAlias(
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
        let id = ObjectIdentifier(session)
        precondition(registry.table[session: id].lifecycleGeneration < .max, "Session lifecycle generation exhausted")
        registry.table[session: id].lifecycleGeneration += 1
        return registry.table[session: id].lifecycleGeneration
    }

    func currentSessionLifecycleGeneration(for session: DocumentSession) -> UInt64 {
        registry.table[session: ObjectIdentifier(session)].lifecycleGeneration
    }

    private func finishSessionEviction(_ eviction: WorkspaceSessionEviction, session: DocumentSession) -> Bool {
        let id = ObjectIdentifier(session)
        let record = registry.table[session: id]
        guard !protectedSessionURLs().contains(eviction.url), !installedSessionURLs().contains(eviction.url),
              record.indeterminateWrite == nil, !record.hasIndeterminateMutation, !record.hasMutationWriteFence
        else { return false }
        if eviction.requiresSave || session.isDirty {
            do { try save(session: session) } catch {
                present(error, title: "Could Not Save Warm File")
                return false
            }
        }
        guard !session.isDirty else { return false }
        cancelAutosave(for: session)
        registry.cancelExternalReloadTask(for: id)
        registry.setPendingExternalReloadApplication(nil, for: id)
        registry.table[session: id].cleanDetachedRecord = nil
        registry.table[session: id].externalDiskEventGeneration = 0
        registry.table[session: id].anchoredFileBinding = nil
        registry.table[session: id].unanchoredOwnershipProof = nil
        discardEditorImageAssetDocumentAuthority(for: session)
        registry.setIndeterminateWrite(nil, for: id)
        registry.table[session: id].indeterminateWriteContext = nil
        registry.setIndeterminateMutation(false, for: id)
        registry.setWarmSession(nil, at: eviction.url)
        if !isRetiredEditorSession(session) {
            removeEditorDocumentBindingRegistration(for: session)
            registry.table[url: eviction.url].lastKnownDiskHash = nil
            registry.table[url: eviction.url].lastKnownDiskModificationDate = nil
        }
        releaseRetainedWorkspaceAuthorityIfUnreferenced(for: session)
        return true
    }

    private func firstNodeResolvingAlias(
        in node: WorkspaceFileNode, canonicalRelativePath: String, foldedTarget: String, rootURL: URL
    ) -> WorkspaceFileNode? {
        if node.isEditableMarkdown, node.canAlias(foldedPath: foldedTarget),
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

extension WorkspaceFileNode {
    var isSymbolicLink: Bool {
        mutationExpectation?.kind == .symbolicLink
    }

    /// Whether this row can stand for a file at another path: a link, or the same name in
    /// another case or Unicode form. `foldedPath` is that path, precomposed and lowercased.
    func canAlias(foldedPath: String) -> Bool {
        isSymbolicLink || relativePath.precomposedStringWithCanonicalMapping.lowercased() == foldedPath
    }
}
