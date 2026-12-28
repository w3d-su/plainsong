import Foundation
import MarkdownCore
import WorkspaceKit

enum WorkspaceReloadRetry: Error { case documentStateChanged }

enum WorkspaceReloadDocumentDisposition {
    case present(nodeID: WorkspaceFileNode.ID)
    case missing(session: DocumentSession, key: URL)
    case unrelated
}

private struct ReloadDispositionTarget {
    let fileURL: URL, lexicalRel: String, canonicalRel: String?, key: URL, curLoc: FSLocation?
}

struct WorkspaceReloadCurrentSessionState: Equatable {
    let version: Int, fileURL: URL?, fileKind: FileKind, isDirty: Bool, isUneditedCleanDetach: Bool, stateURL: URL?
    let binding: AnchoredWorkspaceSessionFileBinding?, indeterminateWrite: WorkspaceIndeterminateFileWrite?
    let indeterminateContext: IndeterminateSessionWriteContext?, isDetached: Bool, pendingExternalText: String?
    let pendingExternalVersion: ObservedRetainedFileVersion?, lastKnownDiskHash: String?
    let lastKnownDiskModificationDate: Date?, externalChangeURL: URL?, missingFileURL: URL?

    static func == (lhs: Self, rhs: Self) -> Bool {
        sameURL(lhs.fileURL, rhs.fileURL) && lhs.fileKind == rhs.fileKind && lhs.isDirty == rhs.isDirty
            && lhs.isUneditedCleanDetach == rhs.isUneditedCleanDetach && sameURL(lhs.stateURL, rhs.stateURL)
            && lhs.binding == rhs.binding && lhs.indeterminateWrite == rhs.indeterminateWrite
            && lhs.indeterminateContext == rhs.indeterminateContext && lhs.isDetached == rhs.isDetached
            && sameText(lhs.pendingExternalText, rhs.pendingExternalText)
            && lhs.pendingExternalVersion == rhs.pendingExternalVersion
            && lhs.lastKnownDiskHash == rhs.lastKnownDiskHash
            && lhs.lastKnownDiskModificationDate == rhs.lastKnownDiskModificationDate
            && sameURL(lhs.externalChangeURL, rhs.externalChangeURL) && sameURL(lhs.missingFileURL, rhs.missingFileURL)
    }

    private static func sameURL(_ lhs: URL?, _ rhs: URL?) -> Bool {
        lhs.map { left in rhs.map { left.matchesPath($0) } ?? false } ?? (rhs == nil)
    }

    private static func sameText(_ lhs: String?, _ rhs: String?) -> Bool {
        lhs.map { left in rhs.map { ExactSourceText.matches(left, $0) } ?? false } ?? (rhs == nil)
    }
}

@MainActor
extension AppState {
    func scheduleWorkspaceReload(root: URL, selectFirstIfNeeded: Bool, errorTitle: String) {
        let gen = advanceWorkspaceGeneration(), scanner = registry.directoryScanner
        let pruning = workspaceScanPruning(root: root)
        workspaceRootContext.workspaceWatcher?.setEventPathFilter(.init(rootURL: root, pruning: pruning))
        workspaceRootContext.workspaceReloadTask?.cancel()
        let context = workspaceRootContext
        workspaceRootContext.workspaceReloadTask = Task { @MainActor [weak self, weak context, scanner] in
            do {
                let capture = try await scanner.snapshotCapture(root: root, pruning: pruning)
                while let context, !Task.isCancelled, context.workspaceGeneration == gen {
                    guard let facade = context.facades.first ?? self,
                          facade.workspaceRootContext === context else { return }
                    do {
                        try await facade.reloadWorkspaceCapture(
                            root: root, scanner: scanner, initialCapture: capture,
                            generation: gen, selectFirstIfNeeded: selectFirstIfNeeded && facade === self
                        ); return
                    } catch is CancellationError {
                        guard facade.workspaceRootContext !== context || facade.workspaceRootURL == nil else { return }
                    }
                }
            } catch is CancellationError { return } catch {
                guard let context, let facade = context.facades.first ?? self, facade.workspaceRootContext === context,
                      facade.isCurrentWorkspaceReload(root: root, generation: gen) else { return }
                if context.workspaceSnapshot == nil, let auth = context.registrationAuthority,
                   facade.registry.workspaceRoots[auth]?
                       .context === context { facade.registry.workspaceRoots[auth] = nil }
                facade.present(error, title: errorTitle)
            }
        }
    }

    func reloadWorkspaceTree(root: URL, selectFirstIfNeeded: Bool) async throws {
        let gen = advanceWorkspaceGeneration()
        let capture = try await registry.directoryScanner.snapshotCapture(
            root: root,
            pruning: workspaceScanPruning(root: root)
        )
        try await reloadWorkspaceCapture(
            root: root, scanner: registry.directoryScanner, initialCapture: capture,
            generation: gen, selectFirstIfNeeded: selectFirstIfNeeded
        )
    }

    func reloadWorkspaceCapture(
        root: URL, scanner: any WorkspaceDirectoryScanning,
        initialCapture: WorkspaceDirectorySnapshotCapture, generation: UInt64, selectFirstIfNeeded: Bool
    ) async throws {
        var (shouldSelectFirst, capture) = (selectFirstIfNeeded, initialCapture)
        while true {
            guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }
            do {
                try await applyWorkspaceReload(
                    root: root, capture: capture, generation: generation, selectFirstIfNeeded: shouldSelectFirst
                )
                return
            } catch WorkspaceReloadRetry.documentStateChanged {
                shouldSelectFirst = false
                guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }
                capture = try await scanner.snapshotCapture(root: root, pruning: workspaceScanPruning(root: root))
            }
        }
    }

    func applyWorkspaceReload(
        root: URL, capture: WorkspaceDirectorySnapshotCapture, generation: UInt64, selectFirstIfNeeded: Bool
    ) async throws {
        try Task.checkCancellation()
        guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }
        try await proveSelectedRootStillNamesCapture(selectedRoot: root, rootAuthority: capture.rootAuthority)
        try Task.checkCancellation()
        guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }
        let (docAtPrep, stateAtPrep) = (shownSession, workspaceReloadCurrentSessionState())
        var tree = WorkspaceFileTree.reconcile(
            previous: workspaceTree, snapshot: capture.snapshot, options: .init(showAllFiles: windowState.showAllFiles)
        )
        let disposition = try await prepareWorkspaceReloadCurrentDocumentDisposition(
            tree: tree, rootAuthority: capture.rootAuthority
        )
        applyReloadSelection(to: &tree, disposition: disposition, selectFirstIfNeeded: selectFirstIfNeeded)
        guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }
        let preparedFile = try await prepareWorkspaceReloadFile(
            selectedNode: tree.selectedNode, rootAuthority: capture.rootAuthority, selectedRoot: root,
            generation: generation
        )
        try workspaceRootContext.workspaceReloadPostPrepareHook?()
        try await proveSelectedRootStillNamesCapture(selectedRoot: root, rootAuthority: capture.rootAuthority)
        guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }
        guard shownSession === docAtPrep, workspaceReloadCurrentSessionState() == stateAtPrep else {
            throw WorkspaceReloadRetry.documentStateChanged
        }
        let activation = try preparedFile.map {
            try prepareAnchoredFileSessionActivation(
                file: $0.file, at: $0.location, metadata: $0.metadata,
                sha256Digest: $0.sha256Digest, preparedImageAssetAuthority: $0.preparedImageAssetAuthority
            )
        }
        if case let .missing(session, key) = disposition { markSessionDetachedFromMissingFile(session, url: key) }
        if let activation { commitAnchoredFileSessionActivation(activation) }
        let previousSnapshot = workspaceRootContext.workspaceSnapshot
        workspaceRootContext.workspaceSnapshot = capture.snapshot
        workspaceRootContext.workspaceSearchRootAuthority = capture.rootAuthority
        workspaceRootContext.workspaceInstalledCaptureGeneration = generation
        refreshEditorImageThumbnails(previousSnapshot: previousSnapshot, currentSnapshot: capture.snapshot)
        workspaceTree = tree; scheduleCompletionWorkspaceRefresh(workspaceGeneration: generation)
        resumePendingWorkspaceSearchFromUIIfNeeded()
        resumeWorkspaceSearchRefreshIntentIfNeeded(installedRootAuthority: capture.rootAuthority)
        await reconcilePeerWindowsAfterReload(generation: generation)
    }

    private func applyReloadSelection(
        to tree: inout WorkspaceFileTree, disposition: WorkspaceReloadDocumentDisposition, selectFirstIfNeeded: Bool
    ) {
        if selectFirstIfNeeded { tree.selectNode(id: firstEditableNode(in: tree.root)?.id); return }
        switch disposition {
        case let .present(nodeID): tree.selectNode(id: nodeID)
        case .missing: tree.selectNode(id: nil)
        case .unrelated where tree.selectedNode == nil && sharedWorkspaceFacades.count == 1:
            tree.selectNode(id: firstEditableNode(in: tree.root)?.id)
        case .unrelated: break
        }
    }

    private func reconcilePeerWindowsAfterReload(generation: UInt64) async {
        let context = workspaceRootContext, peers = context.facades.filter { $0 !== self }
        guard !peers.isEmpty else { return }
        let tasks = peers.map { peer in
            Task { @MainActor [weak peer, weak context] in
                guard let peer, let context else { return }
                do {
                    try await peer.reconcileSharedWorkspaceWindow(context: context, generation: generation)
                } catch is CancellationError { return } catch {
                    peer.present(error, title: "Could Not Refresh Workspace")
                }
            }
        }
        await withTaskCancellationHandler { for task in tasks {
            await task.value
        } }
        onCancel: { for task in tasks {
            task.cancel()
        } }
    }

    func resumeWorkspaceSearchRefreshIntentIfNeeded(installedRootAuthority: FSRootAuthority) {
        guard let intent = windowState.workspaceSearchRefreshIntent else { return }
        windowState.workspaceSearchRefreshIntent = nil
        guard intent.rootURL.matchesPath(installedRootAuthority.originalRootURL),
              intent.rootExpectation == installedRootAuthority.directoryMutationExpectation,
              workspaceSearchAuthorityMatchesCurrentRoot(installedRootAuthority)
        else { return }
        startWorkspaceSearch(intent.query, cancellingPendingEditorNavigation: false)
    }

    func prepareWorkspaceReloadFile(
        selectedNode: WorkspaceFileNode?, rootAuthority: FSRootAuthority, selectedRoot: URL, generation: UInt64
    ) async throws -> PreparedWorkspaceReloadFile? {
        guard let selectedNode, selectedNode.isEditableMarkdown else { return nil }
        try workspaceRootContext.workspaceReloadPostProofHook?(); try Task.checkCancellation()
        guard isCurrentWorkspaceReload(root: selectedRoot, generation: generation) else { throw CancellationError() }
        let prepared = try await prepareAnchoredWorkspaceReloadFile(
            rootAuthority: rootAuthority,
            candidateURL: rootAuthority.location(relativePath: selectedNode.relativePath).fileURL
        )
        try workspaceRootContext.workspaceReloadPostLoadHook?(); try Task.checkCancellation()
        guard isCurrentWorkspaceReload(root: selectedRoot, generation: generation) else { throw CancellationError() }
        return prepared
    }

    func prepareWorkspaceReloadCurrentDocumentDisposition(
        tree: WorkspaceFileTree, rootAuthority: FSRootAuthority
    ) async throws -> WorkspaceReloadDocumentDisposition {
        let session = shownSession
        guard let target = try resolveReloadDispositionTarget(session: session, rootAuthority: rootAuthority) else {
            return .unrelated
        }
        if let exact = firstNode(in: tree.root, relativePath: target.lexicalRel), exact.isEditableMarkdown {
            return .present(nodeID: exact.id)
        }
        if let matchingNodeID = await findReloadMatchingNodeID(
            editableNodes: editableWorkspaceNodes(in: tree.root), rootAuthority: rootAuthority,
            fileURL: target.fileURL, canonicalRel: target.canonicalRel, lexicalRel: target.lexicalRel
        ) { return .present(nodeID: matchingNodeID) }
        guard let curLoc = target.curLoc else { return .unrelated }
        let status = await Task.detached(priority: .utility) { WorkspaceNoFollowFileInspector.status(at: curLoc) }.value
        switch status {
        case .missing: return .missing(session: session, key: target.key)
        case .regular: return .unrelated
        case .symbolicLink: throw WorkspaceAnchoredFileSystemError.symbolicLink
        case .notRegularFile: throw WorkspaceAnchoredFileSystemError.notRegularFile
        case .unreadable: throw WorkspaceAnchoredFileSystemError.unreadable
        }
    }

    private func resolveReloadDispositionTarget(
        session: DocumentSession, rootAuthority: FSRootAuthority
    ) throws -> ReloadDispositionTarget? {
        guard let fileURL = sessionStateURL(for: session) else { return nil }
        let unanchoredLoc: FSLocation? =
            if case let .proven(proof)? = registry[session].unanchoredOwnershipProof {
                proof.installedWorkspaceLocation
            } else { nil }
        let retainedLoc = retainedAnchoredSessionLocation(for: session) ?? unanchoredLoc
        if let retainedLoc, retainedLoc.rootAuthority != rootAuthority {
            guard (try? rootAuthority.relativePath(forFileURL: retainedLoc.fileURL)) != nil else { return nil }
            throw AppStateError.invalidSessionIdentity(fileURL)
        }
        guard let lexicalRel = retainedLoc?.relativePath ?? (try? rootAuthority.relativePath(forFileURL: fileURL))
        else {
            return nil
        }
        let isSameRoot = retainedLoc?.rootAuthority == rootAuthority
        let curLoc = isSameRoot ? retainedLoc : try rootAuthority.location(relativePath: lexicalRel)
        return .init(
            fileURL: fileURL, lexicalRel: lexicalRel, canonicalRel: isSameRoot ? retainedLoc?.relativePath : nil,
            key: retainedLoc?.fileURL ?? fileURL, curLoc: curLoc
        )
    }

    private func findReloadMatchingNodeID(
        editableNodes: [WorkspaceFileNode], rootAuthority: FSRootAuthority,
        fileURL: URL, canonicalRel: String?, lexicalRel: String
    ) async -> WorkspaceFileNode.ID? {
        await Task.detached(priority: .utility) {
            let target = canonicalRel ?? (try? rootAuthority.canonicalizedLocation(forFileURL: fileURL).relativePath) ??
                lexicalRel
            if let exact = editableNodes
                .first(where: { ExactSourceText.matches($0.relativePath, target) }) { return exact.id }
            let folded = target.precomposedStringWithCanonicalMapping.lowercased()
            for node in editableNodes
                where node.relativePath.precomposedStringWithCanonicalMapping.lowercased() == folded
            {
                guard let url = try? rootAuthority.location(relativePath: node.relativePath).fileURL,
                      let loc = try? rootAuthority.canonicalizedLocation(forFileURL: url)
                else { continue }
                if ExactSourceText.matches(loc.relativePath, target) { return node.id }
            }
            return nil
        }.value
    }

    func workspaceScanPruning(root: URL) -> WorkspaceScanPruning {
        guard !sharedWorkspaceFacades.contains(where: \.windowState.showAllFiles) else { return .none }
        let knownAuth = matchingKnownRootAuthority(for: root)
        let rawSpellings = knownAuth.map {
            Set([root, $0.originalRootURL, $0.canonicalRootURL]
                .map { $0.standardizedFileURL.path(percentEncoded: false) })
        } ?? Self.pathSpellings(of: root)
        let prefixes = Set(rawSpellings.map { $0.hasSuffix("/") ? $0 : $0 + "/" })
        let namesRoot: (FSRootAuthority) -> Bool = { auth in
            auth == knownAuth || [auth.originalRootURL, auth.canonicalRootURL].contains {
                let path = $0.standardizedFileURL.path(percentEncoded: false)
                return prefixes.contains(path.hasSuffix("/") ? path : path + "/")
            }
        }
        let installedAuth = workspaceRootContext.workspaceSearchRootAuthority.flatMap { namesRoot($0) ? $0 : nil }
        var retained: Set<String> = []
        for session in registry.sessions(from: [.windowDocuments, .warmCache]) {
            collectRetainedPaths(
                for: session, namesRoot: namesRoot, installedAuth: installedAuth, prefixes: prefixes, into: &retained
            )
        }
        return .ignoredDirectories(retaining: retained)
    }

    private func matchingKnownRootAuthority(for root: URL) -> FSRootAuthority? {
        [workspaceRootContext.workspaceSearchRootAuthority, workspaceRootContext.registrationAuthority]
            .compactMap(\.self).first { $0.originalRootURL.matchesPath(root) }
    }

    private func collectRetainedPaths(
        for session: DocumentSession, namesRoot: (FSRootAuthority) -> Bool,
        installedAuth: FSRootAuthority?, prefixes: Set<String>, into retained: inout Set<String>
    ) {
        if let loc = retainedAnchoredSessionLocation(for: session) {
            if namesRoot(loc.rootAuthority) { retained.insert(loc.relativePath) }
            return
        }
        guard let fileURL = sessionStateURL(for: session) else { return }
        if let installedAuth, let rel = try? installedAuth.relativePath(forFileURL: fileURL) {
            retained.insert(rel); return
        }
        let spellings: Set<String> =
            if case let .proven(proof)? = registry[session].unanchoredOwnershipProof {
                Set([fileURL, proof.location.fileURL].map { $0.standardizedFileURL.path(percentEncoded: false) })
            } else {
                Self.pathSpellings(of: fileURL)
            }
        for path in spellings {
            for prefix in prefixes where path.hasPrefix(prefix) {
                retained.insert(String(path.dropFirst(prefix.count)))
            }
        }
    }

    func workspaceReloadCurrentSessionState() -> WorkspaceReloadCurrentSessionState {
        let session = shownSession, stateURL = sessionStateURL(for: session)
        let (rec, urlRec) = (registry[session], stateURL.map { registry[$0] })
        let isDetached = urlRec?.isDetached ?? false
        return .init(
            version: session.version, fileURL: session.fileURL, fileKind: session.fileKind, isDirty: session.isDirty,
            isUneditedCleanDetach: isDetached && stateURL.map { isUneditedSinceCleanDetach(session, at: $0) } == true,
            stateURL: stateURL, binding: rec.anchoredFileBinding, indeterminateWrite: rec.indeterminateWrite,
            indeterminateContext: rec.indeterminateWriteContext, isDetached: isDetached,
            pendingExternalText: urlRec?.pendingExternalText,
            pendingExternalVersion: urlRec?.pendingExternalFileVersion,
            lastKnownDiskHash: urlRec?.lastKnownDiskHash,
            lastKnownDiskModificationDate: urlRec?.lastKnownDiskModificationDate,
            externalChangeURL: windowState.externalChangePrompt?.fileURL,
            missingFileURL: windowState.missingFilePrompt?.fileURL
        )
    }

    func isCurrentWorkspaceReload(root: URL, generation: UInt64) -> Bool {
        !Task.isCancelled && workspaceRootContext.workspaceGeneration == generation
            && workspaceRootURL?.matchesPath(root) == true
    }

    func editableWorkspaceNodes(in root: WorkspaceFileNode) -> [WorkspaceFileNode] {
        (root.isEditableMarkdown ? [root] : []) + root.children.flatMap { editableWorkspaceNodes(in: $0) }
    }
}
