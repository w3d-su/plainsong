import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func canonicalSessionURL(for url: URL) throws -> URL {
        // Standalone sessions establish their descriptor-bound parent authority in
        // `activateFileSession`. Do not normalize the panel URL first:
        // `standardizedFileURL` silently decomposes NFC path components to NFD before that
        // capture can preserve the literal leaf spelling.
        guard workspaceRootURL != nil else {
            return url
        }
        let resolvedURL = url.standardizedFileURL.resolvingSymlinksInPath()
        if let workspaceRootURL {
            _ = try WorkspaceRootContainment.relativePath(
                for: resolvedURL,
                rootURL: workspaceRootURL
            )
        }
        return resolvedURL
    }

    /// `revealingAncestors` also expands the folders above the row, as a sidebar click on it
    /// would have needed.
    func synchronizeWorkspaceTreeSelection(
        for session: DocumentSession,
        revealingAncestors: Bool = false
    ) {
        guard let rootAuthority = workspaceSearchRootAuthority,
              workspaceInstalledCaptureGeneration == workspaceGeneration,
              let location = retainedManagedSessionLocation(for: session),
              location.rootAuthority == rootAuthority,
              var tree = workspaceTree
        else {
            return
        }
        guard let node = firstNode(
            in: tree.root,
            canonicalRelativePath: location.relativePath,
            rootURL: rootAuthority.originalRootURL
        ) else {
            // A file the scan leaves out (a hidden file) has no row; don't keep the old one lit.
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
            workspaceTreeRevealRequest &+= 1
        }
        workspaceTree = tree
    }

    func beginEditorDocumentSessionRetirement(
        canonicalURL: URL,
        session: DocumentSession,
        installations: Set<EditorDocumentBindingInstallation>,
        securityScopedAuthorityOwner: RetiredWorkspaceAuthorityOwner?
    ) {
        let sessionIdentity = ObjectIdentifier(session)
        let shouldRestartDiskInspection = externalDiskInspectionTasks[sessionIdentity] != nil
        let bindingIDs = Set(installations.map(\.bindingID))
        var retirement: RetiredEditorDocumentSession
        if let existing = retiredEditorDocumentSessions[canonicalURL] {
            guard existing.session === session else {
                preconditionFailure("Duplicate active/retired session ownership for \(canonicalURL.path)")
            }
            retirement = existing
            retirement.bindingIDs.formUnion(bindingIDs)
            retirement.awaitingInstallations.formUnion(installations)
        } else {
            retirement = RetiredEditorDocumentSession(
                canonicalURL: canonicalURL,
                session: session,
                bindingIDs: bindingIDs,
                awaitingInstallations: installations,
                securityScopedAuthorityOwners: []
            )
        }

        if let securityScopedAuthorityOwner,
           !retirement.securityScopedAuthorityOwners.contains(where: {
               $0 === securityScopedAuthorityOwner
           })
        {
            securityScopedAuthorityOwner.retain(session)
            retirement.securityScopedAuthorityOwners.append(securityScopedAuthorityOwner)
        }
        retiredEditorDocumentSessions[canonicalURL] = retirement
        _ = advanceSessionLifecycle(for: session)
        if shouldRestartDiskInspection || deferredExternalChangeResolutions[canonicalURL] != nil {
            handleExternalChange(for: session, advancingDiskEvent: false)
        }
        moveCurrentAutosaveToBackground(for: session)
    }

    func discardRetiredEditorDocumentSession(
        _ session: DocumentSession,
        canonicalURL: URL
    ) {
        let sessionIdentity = ObjectIdentifier(session)
        guard !indeterminateWorkspaceMutationSessions.contains(sessionIdentity) else {
            cancelAutosave(for: session)
            return
        }
        if let retirement = retiredEditorDocumentSessions[canonicalURL],
           retirement.session === session
        {
            retiredEditorDocumentSessions[canonicalURL] = nil
            for owner in retirement.securityScopedAuthorityOwners {
                owner.release(session)
            }
        }

        let discardedInstallations = Set(editorBindingInstallations.compactMap { installation, owner in
            owner === session ? installation : nil
        })
        for installation in discardedInstallations {
            pendingEditorSourceInstallations[installation] = nil
            editorBindingInstallations[installation] = nil
            registry.editorInstallationWindows[installation] = nil
            supersededEditorWriterInstallations.remove(installation)
        }
        editorWriterInstallations[sessionIdentity] = nil
        externalDiskInspectionTasks.removeValue(forKey: sessionIdentity)?.task.cancel()
        externalReloadTasks.removeValue(forKey: sessionIdentity)?.task.cancel()
        pendingExternalReloadApplications[sessionIdentity] = nil
        deferredExternalChangeResolutions[canonicalURL] = nil
        externalResolutionIntentCaptures[canonicalURL] = nil
        clearExternalChangeConflict(at: canonicalURL)
        detachedSessionURLs.remove(canonicalURL)
        anchoredSessionFileBindings[sessionIdentity] = nil
        unanchoredManagedSessionOwnershipProofs[sessionIdentity] = nil
        discardEditorImageAssetDocumentAuthority(for: session)
        indeterminateSessionWrites[sessionIdentity] = nil
        indeterminateSessionWriteContexts[sessionIdentity] = nil
        indeterminateWorkspaceMutationSessions.remove(sessionIdentity)
        removeEditorDocumentBindingRegistration(for: session)
    }

    func firstUnretirableExternalConflict(
        excluding retiredSessions: Set<ObjectIdentifier>,
        among candidates: [DocumentSession]? = nil
    ) -> URL? {
        let pool = candidates ?? registry.sessions(from: [.warmCache, .fileBackedWindowDocuments])
        return pool
            .filter { !retiredSessions.contains(ObjectIdentifier($0)) }
            .compactMap { session -> URL? in
                guard session.isDirty,
                      let url = sessionStateURL(for: session),
                      pendingExternalTexts[url] != nil || pendingExternalFileVersions[url] != nil
                else {
                    return nil
                }
                return url
            }
            .sorted { $0.absoluteString < $1.absoluteString }
            .first
    }

    /// The one retired session `recoverRetiredSession` would activate, without releasing it.
    func retiredSessionMatch(
        for canonicalURL: URL,
        matching candidateLocation: WorkspaceFileSystemLocation
    ) -> (key: URL, retirement: RetiredEditorDocumentSession)? {
        let matches = retiredEditorDocumentSessions.compactMap { key, retirement in
            if retainedManagedSessionLocation(for: retirement.session) == candidateLocation,
               let retiredURL = sessionStateURL(for: retirement.session),
               exactFileURLSpellingMatches(retiredURL, canonicalURL)
            {
                return (key, retirement)
            }
            return nil
        }
        guard matches.count == 1, let match = matches.first else { return nil }
        return (match.0, match.1)
    }

    func recoverRetiredSession(
        for canonicalURL: URL,
        matching candidateLocation: WorkspaceFileSystemLocation
    ) -> DocumentSession? {
        guard let match = retiredSessionMatch(for: canonicalURL, matching: candidateLocation) else {
            return nil
        }
        // #85 releases a fully ended standalone retirement at activation. WS3B's
        // multi-window extension keeps the record only while exact installations
        // are still live, so their late commits and revocations remain authorized.
        if match.1.awaitingInstallations.isEmpty {
            retiredEditorDocumentSessions[match.0] = nil
            for owner in match.1.securityScopedAuthorityOwners {
                owner.release(match.1.session)
            }
        }
        return match.1.session
    }

    /// `pendingExternal*` and `detachedSessionURLs` intentionally use the exact retained URL
    /// spelling as their App-state key. Before another session can use that same lexical key,
    /// prove that any stateful owner has the same retained authority; a replacement parent B
    /// must never inherit or clear A's conflict/detachment/quarantine state merely because the
    /// pathname is identical.
    func hasStatefulRetainedAuthorityCollision(
        at canonicalURL: URL,
        candidateLocation: WorkspaceFileSystemLocation,
        excludingRecoveryID: UUID? = nil,
        retaining: (DocumentSession) -> Bool = { _ in true }
    ) -> Bool {
        if isWorkspaceMutationRecoveryCandidate(
            candidateLocation,
            excludingRecoveryID: excludingRecoveryID
        ) {
            return true
        }
        let hasURLKeyedState = pendingExternalTexts[canonicalURL] != nil
            || pendingExternalFileVersions[canonicalURL] != nil
            || detachedSessionURLs.contains(canonicalURL)
        let sessions = registry.sessions(from: [
            .warmCache, .retired, .editorBindings, .editorInstallations, .mutationRecovery, .fileBackedWindowDocuments,
        ])

        var foundURLKeyedStateOwner = false
        for session in sessions {
            let sessionIdentity = ObjectIdentifier(session)
            guard let stateURL = sessionStateURL(for: session),
                  exactFileURLSpellingMatches(stateURL, canonicalURL)
            else {
                continue
            }
            if hasURLKeyedState {
                foundURLKeyedStateOwner = true
            }
            let hasSessionState = hasURLKeyedState
                || indeterminateSessionWrites[sessionIdentity] != nil
                || indeterminateSessionWriteContexts[sessionIdentity] != nil
                || indeterminateWorkspaceMutationSessions.contains(sessionIdentity)
            // A closing root prunes the state of a released owner. Count that owner above
            // so we still distinguish it from a fence with no provable owner at all.
            guard hasSessionState, retaining(session) else { continue }

            if indeterminateWorkspaceMutationSessions.contains(sessionIdentity) {
                return true
            }

            guard let retainedLocation = retainedManagedSessionLocation(for: session) else {
                // An unavailable proof cannot establish that B is distinct from the stateful A.
                return true
            }
            if retainedLocation != candidateLocation {
                return true
            }
        }
        // A URL-keyed fence with no retained owner is itself unprovable authority state; do not
        // let a new capture consume it just because no mutable session URL happened to match.
        return hasURLKeyedState && !foundURLKeyedStateOwner
    }

    /// The only authority location eligible to identify an already-managed session. This never
    /// reconstructs a location from the mutable display URL: a cache/retirement hit without a
    /// retained proof must fail closed rather than bind a replacement namespace.
    func retainedManagedSessionLocation(
        for session: DocumentSession
    ) -> WorkspaceFileSystemLocation? {
        if let location = retainedAnchoredSessionLocation(for: session) {
            return location
        }
        if case let .proven(proof)? = unanchoredManagedSessionOwnershipProofs[
            ObjectIdentifier(session)
        ] {
            return proof.location
        }
        return nil
    }

    func hasConflictingPhysicalSessionOwnership(
        _ expectedIdentity: WorkspaceFileSystemIdentity,
        excluding candidateSession: DocumentSession
    ) -> Bool {
        fileOwnershipCandidates.contains {
            $0 !== candidateSession && owns($0, identity: expectedIdentity)
        }
    }

    /// Sessions with unsaved text for a file that is about to be opened as `location`, through
    /// another folder than theirs. Their editors can still be live.
    func unsavedSessions(
        ofFileAt location: WorkspaceFileSystemLocation,
        identity: WorkspaceFileSystemIdentity
    ) -> [DocumentSession] {
        fileOwnershipCandidates.filter { session in
            guard session.isDirty || hasPendingEditorSource(for: session),
                  retainedManagedSessionLocation(for: session) != location
            else { return false }
            // The path as well: another app may have replaced the file since it was read.
            return owns(session, identity: identity)
                || sessionStateURL(for: session).map {
                    exactFileURLSpellingMatches($0, location.fileURL)
                } == true
        }
    }

    /// Retirements that hold the file at `location`, by path or by identity. The identity finds
    /// one under another spelling of the name or through a hard link.
    func retirementURLs(
        ofFileAt location: WorkspaceFileSystemLocation,
        identity: WorkspaceFileSystemIdentity
    ) -> [URL] {
        retiredEditorDocumentSessions.compactMap { url, retirement in
            exactFileURLSpellingMatches(url, location.fileURL) || owns(retirement.session, identity: identity)
                ? url
                : nil
        }
    }

    private var fileOwnershipCandidates: [DocumentSession] {
        registry.sessions(from: [
            .warmCache, .retired, .editorBindings, .editorInstallations, .fileBackedWindowDocuments,
        ])
    }

    private func owns(_ session: DocumentSession, identity: WorkspaceFileSystemIdentity) -> Bool {
        let sessionIdentity = ObjectIdentifier(session)
        if anchoredSessionFileBindings[sessionIdentity]?.identity == identity { return true }
        if case let .proven(proof)? = unanchoredManagedSessionOwnershipProofs[sessionIdentity] {
            return proof.identity == identity
        }
        return false
    }

    func handleSessionEvictions(_ evictions: [WorkspaceSessionEviction]) {
        var pending = evictions
        var nextIndex = 0
        var retainedURLs: Set<URL> = []
        while nextIndex < pending.count {
            let eviction = pending[nextIndex]
            nextIndex += 1
            guard let session = registry.warmSession(at: eviction.url) else { continue }
            if finishSessionEviction(eviction, session: session) { continue }

            // A failed or fenced candidate stays protected for this entire pass.
            // If every candidate fails, retain the over-limit cache until a later pass.
            retainedURLs.insert(eviction.url)
            pending.append(contentsOf: sessionPolicy.access(
                eviction.url,
                isDirty: session.isDirty,
                protectedURLs: protectedSessionURLs().union(retainedURLs),
                installedURLs: installedSessionURLs()
            ))
        }
    }

    func reconcileSessionPolicyAfterEditorLeaseChange() {
        handleSessionEvictions(sessionPolicy.trim(
            protectedURLs: protectedSessionURLs(),
            installedURLs: installedSessionURLs()
        ))
    }

    /// Editor-binding installations, plus every connected window's shown session.
    /// These stay warm without consuming the eight-session capacity.
    func installedSessionURLs() -> Set<URL> {
        var urls: Set<URL> = []
        for session in editorBindingInstallations.values {
            if let installedURL = sessionStateURL(for: session) {
                urls.insert(installedURL)
            }
        }
        for session in registry.sessions(from: [.windowDocuments]) {
            if let shownURL = sessionStateURL(for: session) {
                urls.insert(shownURL)
            }
        }
        return urls
    }

    func protectedSessionURLs() -> Set<URL> {
        var urls = Set(retiredEditorDocumentSessions.keys)
        // A clean session can hold an unresolved external conflict (a change that arrived
        // during IME composition). Evicting it would orphan the URL-keyed conflict, and
        // `hasStatefulRetainedAuthorityCollision` would then refuse to reopen the file.
        urls.formUnion(pendingExternalTexts.keys)
        urls.formUnion(pendingExternalFileVersions.keys)
        for (sessionIdentity, context) in indeterminateSessionWriteContexts
            where indeterminateSessionWrites[sessionIdentity] != nil
        {
            urls.insert(context.location.fileURL)
        }
        let managedSessions = registry.sessions(from: [
            .warmCache, .retired, .editorBindings, .editorInstallations, .fileBackedWindowDocuments,
        ])
        for session in managedSessions {
            let identity = ObjectIdentifier(session)
            guard indeterminateWorkspaceMutationSessions.contains(identity)
                || workspaceMutationWriteFences.contains(identity),
                let stateURL = sessionStateURL(for: session)
            else {
                continue
            }
            urls.insert(stateURL)
        }
        return urls
    }

    func firstNode(
        in node: WorkspaceFileNode,
        canonicalRelativePath: String,
        rootURL: URL
    ) -> WorkspaceFileNode? {
        if let exactNode = firstNode(in: node, relativePath: canonicalRelativePath) {
            return exactNode
        }
        return firstNodeResolvingAlias(
            in: node,
            canonicalRelativePath: canonicalRelativePath,
            rootURL: rootURL
        )
    }

    func firstNode(in node: WorkspaceFileNode, relativePath: String) -> WorkspaceFileNode? {
        if ExactSourceText.matches(node.relativePath, relativePath) {
            return node
        }

        for child in node.children {
            if let match = firstNode(in: child, relativePath: relativePath) {
                return match
            }
        }
        return nil
    }
}

@MainActor
private extension AppState {
    func finishSessionEviction(
        _ eviction: WorkspaceSessionEviction,
        session: DocumentSession
    ) -> Bool {
        let sessionIdentity = ObjectIdentifier(session)
        let blocksEviction = protectedSessionURLs().contains(eviction.url)
            || installedSessionURLs().contains(eviction.url)
            || indeterminateSessionWrites[sessionIdentity] != nil
            || indeterminateWorkspaceMutationSessions.contains(sessionIdentity)
            || workspaceMutationWriteFences.contains(sessionIdentity)
        if blocksEviction {
            return false
        }
        if eviction.requiresSave || session.isDirty {
            do {
                try save(session: session)
            } catch {
                present(error, title: "Could Not Save Warm File")
                return false
            }
        }
        guard !session.isDirty else { return false }
        cancelAutosave(for: session)
        anchoredSessionFileBindings[sessionIdentity] = nil
        unanchoredManagedSessionOwnershipProofs[sessionIdentity] = nil
        discardEditorImageAssetDocumentAuthority(for: session)
        indeterminateSessionWrites[sessionIdentity] = nil
        indeterminateSessionWriteContexts[sessionIdentity] = nil
        indeterminateWorkspaceMutationSessions.remove(sessionIdentity)
        registry.setWarmSession(nil, at: eviction.url)
        if !isRetiredEditorSession(session) {
            removeEditorDocumentBindingRegistration(for: session)
        }
        releaseRetainedWorkspaceAuthorityIfUnreferenced(for: session)
        return true
    }

    func firstNodeResolvingAlias(
        in node: WorkspaceFileNode,
        canonicalRelativePath: String,
        rootURL: URL
    ) -> WorkspaceFileNode? {
        if node.isEditableMarkdown,
           let nodeURL = try? WorkspaceRootContainment.containedURL(
               rootURL: rootURL,
               relativePath: node.relativePath
           ),
           let nodePath = try? WorkspaceRootContainment.relativePath(
               for: nodeURL,
               rootURL: rootURL
           ),
           ExactSourceText.matches(nodePath, canonicalRelativePath)
        {
            return node
        }

        for child in node.children {
            if let match = firstNodeResolvingAlias(
                in: child,
                canonicalRelativePath: canonicalRelativePath,
                rootURL: rootURL
            ) {
                return match
            }
        }
        return nil
    }
}
