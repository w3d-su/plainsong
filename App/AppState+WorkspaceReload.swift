import Foundation
import MarkdownCore
import WorkspaceKit

enum WorkspaceReloadRetry: Error { case documentStateChanged }

enum WorkspaceReloadDocumentDisposition {
    case present(nodeID: WorkspaceFileNode.ID), missing(session: DocumentSession, key: URL), unrelated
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
        let sameURL: (URL?, URL?) -> Bool = { left, right in
            left.map { url in right.map { url.matchesPath($0) } ?? false } ?? (right == nil)
        }
        let sameTxt: (String?, String?) -> Bool = { left, right in
            left.map { txt in right.map { ExactSourceText.matches(txt, $0) } ?? false } ?? (right == nil)
        }
        return sameURL(lhs.fileURL, rhs.fileURL) && lhs.fileKind == rhs.fileKind && lhs.isDirty == rhs.isDirty
            && lhs.isUneditedCleanDetach == rhs.isUneditedCleanDetach && sameURL(lhs.stateURL, rhs.stateURL)
            && lhs.binding == rhs.binding && lhs.indeterminateWrite == rhs.indeterminateWrite
            && lhs.indeterminateContext == rhs.indeterminateContext && lhs.isDetached == rhs.isDetached
            && sameTxt(lhs.pendingExternalText, rhs.pendingExternalText)
            && lhs.pendingExternalVersion == rhs.pendingExternalVersion
            && lhs.lastKnownDiskHash == rhs.lastKnownDiskHash
            && lhs.lastKnownDiskModificationDate == rhs.lastKnownDiskModificationDate
            && sameURL(lhs.externalChangeURL, rhs.externalChangeURL) && sameURL(lhs.missingFileURL, rhs.missingFileURL)
    }
}

@MainActor extension AppState {
    func scheduleWorkspaceReload(root: URL, selectFirstIfNeeded: Bool, errorTitle: String) {
        let gen = advanceWorkspaceGeneration(), scanner = registry.directoryScanner
        let pruning = workspaceScanPruning(root: root), context = workspaceRootContext
        context.workspaceWatcher?.setEventPathFilter(.init(rootURL: root, pruning: pruning))
        context.workspaceReloadTask?.cancel()
        context.workspaceReloadTask = Task { @MainActor [weak self, weak context, scanner] in
            do {
                let capture = try await scanner.snapshotCapture(root: root, pruning: pruning)
                while let context, !Task.isCancelled, context.workspaceGeneration == gen {
                    guard let fac = context.facades.first ?? self, fac.workspaceRootContext === context else { return }
                    do {
                        try await fac.reloadWorkspaceCapture(
                            root: root, scanner: scanner, initialCapture: capture,
                            generation: gen, selectFirstIfNeeded: selectFirstIfNeeded && fac === self
                        ); return
                    } catch is CancellationError {
                        guard fac.workspaceRootContext !== context || fac.workspaceRootURL == nil else { return }
                    }
                }
            } catch is CancellationError { return } catch {
                guard let context, let fac = context.facades.first ?? self, fac.workspaceRootContext === context,
                      fac.isCurrentWorkspaceReload(root: root, generation: gen) else { return }
                if context.workspaceSnapshot == nil, let auth = context.registrationAuthority,
                   fac.registry.workspaceRoots[auth]?.context === context { fac.registry.workspaceRoots[auth] = nil }
                fac.present(error, title: errorTitle)
            }
        }
    }

    func reloadWorkspaceTree(root: URL, selectFirstIfNeeded: Bool) async throws {
        let gen = advanceWorkspaceGeneration(), scanner = registry.directoryScanner
        let capture = try await scanner.snapshotCapture(root: root, pruning: workspaceScanPruning(root: root))
        try await reloadWorkspaceCapture(root: root, scanner: scanner, initialCapture: capture, generation: gen,
                                         selectFirstIfNeeded: selectFirstIfNeeded)
    }

    func reloadWorkspaceCapture(
        root: URL, scanner: any WorkspaceDirectoryScanning,
        initialCapture: WorkspaceDirectorySnapshotCapture, generation: UInt64, selectFirstIfNeeded: Bool
    ) async throws {
        var shouldSelectFirst = selectFirstIfNeeded, capture = initialCapture
        while true {
            guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }
            do {
                try await applyWorkspaceReload(root: root, capture: capture, generation: generation,
                                               selectFirstIfNeeded: shouldSelectFirst); return
            } catch WorkspaceReloadRetry.documentStateChanged {
                shouldSelectFirst = false
                guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }
                capture = try await scanner.snapshotCapture(root: root, pruning: workspaceScanPruning(root: root))
            }
        }
    }

    // swiftlint:disable:next function_body_length cyclomatic_complexity
    func applyWorkspaceReload(
        root: URL, capture: WorkspaceDirectorySnapshotCapture, generation: UInt64, selectFirstIfNeeded: Bool
    ) async throws {
        try Task.checkCancellation()
        guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }
        try await proveSelectedRootStillNamesCapture(selectedRoot: root, rootAuthority: capture.rootAuthority)
        try Task.checkCancellation()
        guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }
        let docAtPrep = shownSession, stateAtPrep = workspaceReloadCurrentSessionState()
        var tree = WorkspaceFileTree.reconcile(previous: workspaceTree, snapshot: capture.snapshot,
                                               options: .init(showAllFiles: windowState.showAllFiles))
        let disp = try await prepareWorkspaceReloadCurrentDocumentDisposition(tree: tree,
                                                                              rootAuthority: capture.rootAuthority)
        if selectFirstIfNeeded { tree.selectNode(id: firstEditableNode(in: tree.root)?.id) } else {
            switch disp {
            case let .present(nodeID): tree.selectNode(id: nodeID)
            case .missing: tree.selectNode(id: nil)
            case .unrelated where tree.selectedNode == nil && sharedWorkspaceFacades.count == 1:
                tree.selectNode(id: firstEditableNode(in: tree.root)?.id)
            case .unrelated: break
            }
        }
        guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }
        let preparedFile = try await prepareWorkspaceReloadFile(selectedNode: tree.selectedNode,
                                                                rootAuthority: capture.rootAuthority,
                                                                selectedRoot: root, generation: generation)
        try workspaceRootContext.workspaceReloadPostPrepareHook?()
        try await proveSelectedRootStillNamesCapture(selectedRoot: root, rootAuthority: capture.rootAuthority)
        guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }
        guard shownSession === docAtPrep, workspaceReloadCurrentSessionState() == stateAtPrep else {
            throw WorkspaceReloadRetry.documentStateChanged
        }
        let activation = try preparedFile.map {
            try prepareAnchoredFileSessionActivation(file: $0.file, at: $0.location, metadata: $0.metadata,
                                                     sha256Digest: $0.sha256Digest,
                                                     preparedImageAssetAuthority: $0.preparedImageAssetAuthority)
        }
        if case let .missing(session, key) = disp { markSessionDetachedFromMissingFile(session, url: key) }
        if let activation { commitAnchoredFileSessionActivation(activation) }
        let rctx = workspaceRootContext, prevSnap = rctx.workspaceSnapshot
        rctx.workspaceSnapshot = capture.snapshot; rctx.workspaceSearchRootAuthority = capture.rootAuthority
        rctx.workspaceInstalledCaptureGeneration = generation
        refreshEditorImageThumbnails(previousSnapshot: prevSnap, currentSnapshot: capture.snapshot)
        workspaceTree = tree; scheduleCompletionWorkspaceRefresh(workspaceGeneration: generation)
        resumePendingWorkspaceSearchFromUIIfNeeded()
        resumeWorkspaceSearchRefreshIntentIfNeeded(installedRootAuthority: capture.rootAuthority)
        let peers = rctx.facades.filter { $0 !== self }
        guard !peers.isEmpty else { return }
        let tasks = peers.map { peer in
            Task { @MainActor [weak peer, weak rctx] in
                guard let peer, let rctx else { return }
                do {
                    try await peer.reconcileSharedWorkspaceWindow(context: rctx, generation: generation)
                } catch is CancellationError { return } catch {
                    peer.present(error, title: "Could Not Refresh Workspace")
                }
            }
        }
        await withTaskCancellationHandler {
            for task in tasks {
                await task.value
            }
        } onCancel: { tasks.forEach { $0.cancel() } }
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
        workspaceTree = WorkspaceFileTree.reconcile(previous: workspaceTree, snapshot: snapshot,
                                                    options: .init(showAllFiles: windowState.showAllFiles))
        let gen = ctx.workspaceGeneration
        Task { @MainActor [weak self, weak ctx] in
            guard let self, let ctx else { return }
            do { try await reconcileSharedWorkspaceWindow(context: ctx, generation: gen) } catch is CancellationError {
            } catch {
                if workspaceRootContext === ctx, workspaceRootURL != nil {
                    present(error, title: "Could Not Open Workspace")
                }
            }
        }
    }

    func reconcileSharedWorkspaceWindow(context: WorkspaceRootContext, generation: UInt64) async throws {
        while true {
            guard workspaceRootContext === context, workspaceRootURL != nil,
                  context.workspaceGeneration == generation, context.workspaceInstalledCaptureGeneration == generation,
                  let snapshot = context.workspaceSnapshot, let auth = context.workspaceSearchRootAuthority
            else { throw CancellationError() }
            try Task.checkCancellation(); let ses = shownSession, state = workspaceReloadCurrentSessionState()
            let filter = windowState.showAllFiles, prevTree = workspaceTree
            var tree = WorkspaceFileTree.reconcile(previous: prevTree, snapshot: snapshot,
                                                   options: .init(showAllFiles: filter))
            let disp = try await prepareWorkspaceReloadCurrentDocumentDisposition(tree: tree, rootAuthority: auth)
            guard workspaceRootContext === context, workspaceRootURL != nil, context.workspaceGeneration == generation
            else { throw CancellationError() }
            guard shownSession === ses, workspaceReloadCurrentSessionState() == state,
                  windowState.showAllFiles == filter, workspaceTree == prevTree else { continue }
            switch disp {
            case let .present(nodeID): tree.selectNode(id: nodeID)
            case let .missing(session, key):
                markSessionDetachedFromMissingFile(session, url: key); tree.selectNode(id: nil)
            case .unrelated: break
            }
            workspaceTree = tree; scheduleCompletionWorkspaceRefresh(workspaceGeneration: generation)
            resumePendingWorkspaceSearchFromUIIfNeeded()
            resumeWorkspaceSearchRefreshIntentIfNeeded(installedRootAuthority: auth); return
        }
    }

    func resumeWorkspaceSearchRefreshIntentIfNeeded(installedRootAuthority: FSRootAuthority) {
        guard let intent = windowState.workspaceSearchRefreshIntent else { return }
        windowState.workspaceSearchRefreshIntent = nil
        guard intent.rootURL.matchesPath(installedRootAuthority.originalRootURL),
              intent.rootExpectation == installedRootAuthority.directoryMutationExpectation,
              workspaceSearchAuthorityMatchesCurrentRoot(installedRootAuthority) else { return }
        startWorkspaceSearch(intent.query, cancellingPendingEditorNavigation: false)
    }

    func prepareWorkspaceReloadFile(
        selectedNode: WorkspaceFileNode?, rootAuthority: FSRootAuthority, selectedRoot: URL, generation: UInt64
    ) async throws -> PreparedWorkspaceReloadFile? {
        guard let selectedNode, selectedNode.isEditableMarkdown else { return nil }
        try workspaceRootContext.workspaceReloadPostProofHook?(); try Task.checkCancellation()
        guard isCurrentWorkspaceReload(root: selectedRoot, generation: generation) else { throw CancellationError() }
        let fileStore = registry.fileStore
        let candidateURL = try rootAuthority.location(relativePath: selectedNode.relativePath).fileURL
        let prepared: PreparedWorkspaceReloadFile = try await cancellableDetachedOp {
            let loc = try rootAuthority.canonicalizedLocation(forFileURL: candidateURL)
            let read = try prepareEditorImageAssetDocumentRead(fileStore: fileStore, at: loc)
            return .init(location: loc, file: read.result.file, metadata: read.result.metadata,
                         sha256Digest: read.result.sha256Digest,
                         preparedImageAssetAuthority: read.preparedAuthority)
        }
        try workspaceRootContext.workspaceReloadPostLoadHook?(); try Task.checkCancellation()
        guard isCurrentWorkspaceReload(root: selectedRoot, generation: generation) else { throw CancellationError() }
        return prepared
    }

    // swiftlint:disable:next cyclomatic_complexity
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
        let editable = editableWorkspaceNodes(in: tree.root)
        let matchID: WorkspaceFileNode.ID? = await Task.detached(priority: .utility) {
            let rel = target.canonicalRel
                ?? (try? rootAuthority.canonicalizedLocation(forFileURL: target.fileURL).relativePath)
                ?? target.lexicalRel
            if let exact = editable.first(where: { ExactSourceText.matches($0.relativePath, rel) }) { return exact.id }
            let folded = rel.precomposedStringWithCanonicalMapping.lowercased()
            for node in editable where node.relativePath.precomposedStringWithCanonicalMapping.lowercased() == folded {
                guard let url = try? rootAuthority.location(relativePath: node.relativePath).fileURL,
                      let loc = try? rootAuthority.canonicalizedLocation(forFileURL: url) else { continue }
                if ExactSourceText.matches(loc.relativePath, rel) { return node.id }
            }
            return nil
        }.value
        if let matchID { return .present(nodeID: matchID) }
        guard let curLoc = target.curLoc else { return .unrelated }
        let status = await Task.detached(priority: .utility) { WorkspaceNoFollowFileInspector.status(at: curLoc) }.value
        switch status {
        case .missing: return .missing(session: session, key: target.key)
        case .regular: return .unrelated
        case .symbolicLink: throw WSFSError.symbolicLink
        case .notRegularFile: throw WSFSError.notRegularFile
        case .unreadable: throw WSFSError.unreadable
        }
    }

    private func resolveReloadDispositionTarget(
        session: DocumentSession, rootAuthority: FSRootAuthority
    ) throws -> ReloadDispositionTarget? {
        guard let fileURL = sessionStateURL(for: session) else { return nil }
        let retainedLoc = retainedAnchoredSessionLocation(for: session) ?? retainedWorkspaceFileLocation(for: session)
        if let retainedLoc, retainedLoc.rootAuthority != rootAuthority {
            guard (try? rootAuthority.relativePath(forFileURL: retainedLoc.fileURL)) != nil else { return nil }
            throw AppStateError.invalidSessionIdentity(fileURL)
        }
        guard let lexicalRel = retainedLoc?.relativePath ?? (try? rootAuthority.relativePath(forFileURL: fileURL))
        else { return nil }
        let isSameRoot = retainedLoc?.rootAuthority == rootAuthority
        let curLoc = isSameRoot ? retainedLoc : try rootAuthority.location(relativePath: lexicalRel)
        return .init(fileURL: fileURL, lexicalRel: lexicalRel,
                     canonicalRel: isSameRoot ? retainedLoc?.relativePath : nil,
                     key: retainedLoc?.fileURL ?? fileURL, curLoc: curLoc)
    }

    func workspaceScanPruning(root: URL) -> WorkspaceScanPruning {
        guard !sharedWorkspaceFacades.contains(where: \.windowState.showAllFiles) else { return .none }
        let rctx = workspaceRootContext
        let knownAuth = [rctx.workspaceSearchRootAuthority, rctx.registrationAuthority]
            .compactMap(\.self).first { $0.originalRootURL.matchesPath(root) }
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
        let installedAuth = rctx.workspaceSearchRootAuthority.flatMap { namesRoot($0) ? $0 : nil }
        var retained: Set<String> = []
        for ses in registry.sessions(from: [.windowDocuments, .warmCache]) {
            if let loc = retainedAnchoredSessionLocation(for: ses) {
                if namesRoot(loc.rootAuthority) { retained.insert(loc.relativePath) }; continue
            }
            guard let fileURL = sessionStateURL(for: ses) else { continue }
            if let installedAuth, let rel = try? installedAuth.relativePath(forFileURL: fileURL) {
                retained.insert(rel); continue
            }
            let spellings: Set<String> =
                if case let .proven(proof)? = registry[ses].unanchoredOwnershipProof {
                    Set([fileURL, proof.location.fileURL].map { $0.standardizedFileURL.path(percentEncoded: false) })
                } else { Self.pathSpellings(of: fileURL) }
            for path in spellings {
                for pfx in prefixes where path.hasPrefix(pfx) {
                    retained.insert(String(path.dropFirst(pfx.count)))
                }
            }
        }
        return .ignoredDirectories(retaining: retained)
    }

    func workspaceReloadCurrentSessionState() -> WorkspaceReloadCurrentSessionState {
        let ses = shownSession, stateURL = sessionStateURL(for: ses)
        let rec = registry[ses], urlRec = stateURL.map { registry[$0] }, isDetached = urlRec?.isDetached ?? false
        return .init(
            version: ses.version, fileURL: ses.fileURL, fileKind: ses.fileKind, isDirty: ses.isDirty,
            isUneditedCleanDetach: isDetached && stateURL.map { isUneditedSinceCleanDetach(ses, at: $0) } == true,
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
