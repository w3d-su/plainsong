import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func applyWorkspaceReload(
        root: URL,
        capture: WorkspaceDirectorySnapshotCapture,
        generation: UInt64,
        selectFirstIfNeeded: Bool
    ) async throws {
        try Task.checkCancellation()
        let snapshot = capture.snapshot
        guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }

        try await proveSelectedRootStillNamesCapture(selectedRoot: root, rootAuthority: capture.rootAuthority)
        try Task.checkCancellation()
        guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }

        let docAtPrep = shownSession
        let stateAtPrep = workspaceReloadCurrentSessionState()
        var tree = WorkspaceFileTree.reconcile(
            previous: workspaceTree, snapshot: snapshot, options: .init(showAllFiles: windowState.showAllFiles)
        )
        let disposition = try await prepareWorkspaceReloadCurrentDocumentDisposition(
            tree: tree, rootAuthority: capture.rootAuthority
        )
        applyReloadSelection(to: &tree, disposition: disposition, selectFirstIfNeeded: selectFirstIfNeeded)
        guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }

        let preparedFile = try await prepareWorkspaceReloadFile(
            selectedNode: tree.selectedNode, rootAuthority: capture.rootAuthority,
            selectedRoot: root, generation: generation
        )
        try workspaceRootContext.workspaceReloadPostPrepareHook?()
        try await proveSelectedRootStillNamesCapture(selectedRoot: root, rootAuthority: capture.rootAuthority)
        guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }
        guard shownSession === docAtPrep, workspaceReloadCurrentSessionState() == stateAtPrep else {
            throw WorkspaceReloadRetry.documentStateChanged
        }

        let preparedActivation = try preparedFile.map { prepared in
            try prepareAnchoredFileSessionActivation(
                file: prepared.file, at: prepared.location, metadata: prepared.metadata,
                sha256Digest: prepared.sha256Digest, preparedImageAssetAuthority: prepared.preparedImageAssetAuthority
            )
        }
        if case let .missing(session, key) = disposition {
            markSessionDetachedFromMissingFile(session, url: key)
        }
        if let preparedActivation { commitAnchoredFileSessionActivation(preparedActivation) }

        let previousSnapshot = workspaceRootContext.workspaceSnapshot
        workspaceRootContext.workspaceSnapshot = snapshot
        workspaceRootContext.workspaceSearchRootAuthority = capture.rootAuthority
        workspaceRootContext.workspaceInstalledCaptureGeneration = generation
        refreshEditorImageThumbnails(previousSnapshot: previousSnapshot, currentSnapshot: snapshot)
        workspaceTree = tree
        scheduleCompletionWorkspaceRefresh(workspaceGeneration: generation)
        resumePendingWorkspaceSearchFromUIIfNeeded()
        resumeWorkspaceSearchRefreshIntentIfNeeded(installedRootAuthority: capture.rootAuthority)
        await reconcilePeerWindowsAfterReload(generation: generation)
    }

    private func applyReloadSelection(
        to tree: inout WorkspaceFileTree,
        disposition: PreparedWorkspaceReloadCurrentDocumentDisposition,
        selectFirstIfNeeded: Bool
    ) {
        if selectFirstIfNeeded {
            tree.selectNode(id: firstEditableNode(in: tree.root)?.id)
            return
        }
        switch disposition {
        case let .present(nodeID): tree.selectNode(id: nodeID)
        case .missing: tree.selectNode(id: nil)
        case .unrelated:
            if tree.selectedNode == nil, sharedWorkspaceFacades.count == 1 {
                tree.selectNode(id: firstEditableNode(in: tree.root)?.id)
            }
        }
    }

    private func reconcilePeerWindowsAfterReload(generation: UInt64) async {
        let context = workspaceRootContext
        let peers = context.facades.filter { $0 !== self }
        guard !peers.isEmpty else { return }
        let tasks = peers.map { peer in
            Task { @MainActor [weak peer, weak context] in
                guard let peer, let context else { return }
                do { try await peer.reconcileSharedWorkspaceWindow(context: context, generation: generation)
                } catch is CancellationError { return } catch { peer.present(
                    error,
                    title: "Could Not Refresh Workspace"
                ) }
            }
        }
        await withTaskCancellationHandler {
            for task in tasks {
                await task.value
            }
        } onCancel: {
            for task in tasks {
                task.cancel()
            }
        }
    }

    func resumeWorkspaceSearchRefreshIntentIfNeeded(installedRootAuthority: WorkspaceFileSystemRootAuthority) {
        guard let intent = windowState.workspaceSearchRefreshIntent else { return }
        windowState.workspaceSearchRefreshIntent = nil
        guard exactFileURLSpellingMatches(intent.rootURL, installedRootAuthority.originalRootURL),
              intent.rootExpectation == installedRootAuthority.directoryMutationExpectation,
              workspaceSearchAuthorityMatchesCurrentRoot(installedRootAuthority)
        else { return }
        startWorkspaceSearch(intent.query, cancellingPendingEditorNavigation: false)
    }

    func prepareWorkspaceReloadFile(
        selectedNode: WorkspaceFileNode?, rootAuthority: WorkspaceFileSystemRootAuthority,
        selectedRoot: URL, generation: UInt64
    ) async throws -> PreparedWorkspaceReloadFile? {
        guard let selectedNode, selectedNode.isEditableMarkdown else { return nil }
        try workspaceRootContext.workspaceReloadPostProofHook?()
        try Task.checkCancellation()
        guard isCurrentWorkspaceReload(root: selectedRoot, generation: generation) else { throw CancellationError() }

        let preparedFile = try await prepareAnchoredWorkspaceReloadFile(
            rootAuthority: rootAuthority,
            candidateURL: rootAuthority.location(relativePath: selectedNode.relativePath).fileURL
        )
        try workspaceRootContext.workspaceReloadPostLoadHook?()
        try Task.checkCancellation()
        guard isCurrentWorkspaceReload(root: selectedRoot, generation: generation) else { throw CancellationError() }
        return preparedFile
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func prepareWorkspaceReloadCurrentDocumentDisposition(
        tree: WorkspaceFileTree, rootAuthority: WorkspaceFileSystemRootAuthority
    ) async throws -> PreparedWorkspaceReloadCurrentDocumentDisposition {
        let session = shownSession
        guard let fileURL = sessionStateURL(for: session) else { return .unrelated }

        let unanchoredLoc: WorkspaceFileSystemLocation? =
            if case let .proven(proof)? = registry.table[session: ObjectIdentifier(session)].unanchoredOwnershipProof {
                proof.installedWorkspaceLocation
            } else { nil }
        let retainedLocation = retainedAnchoredSessionLocation(for: session) ?? unanchoredLoc
        if let retainedLocation, retainedLocation.rootAuthority != rootAuthority {
            guard (try? rootAuthority.relativePath(forFileURL: retainedLocation.fileURL)) != nil else {
                return .unrelated
            }
            throw AppStateError.invalidSessionIdentity(fileURL)
        }
        let lexicalRelativePath: String
        if let retainedLocation {
            lexicalRelativePath = retainedLocation.relativePath
        } else if let rel = try? rootAuthority.relativePath(forFileURL: fileURL) {
            lexicalRelativePath = rel
        } else {
            return .unrelated
        }
        let key = retainedLocation?.fileURL ?? fileURL
        let currentLocation = retainedLocation?.rootAuthority == rootAuthority
            ? retainedLocation
            : try rootAuthority.location(relativePath: lexicalRelativePath)

        if let exact = firstNode(in: tree.root, relativePath: lexicalRelativePath), exact.isEditableMarkdown {
            return .present(nodeID: exact.id)
        }
        let editableNodes = editableWorkspaceNodes(in: tree.root)
        let canonicalRelativePath = retainedLocation?.rootAuthority == rootAuthority
            ? retainedLocation?.relativePath : nil
        let matchingNodeID = await Task.detached(priority: .utility) { () -> WorkspaceFileNode.ID? in
            let targetPath = canonicalRelativePath
                ?? (try? rootAuthority.canonicalizedLocation(forFileURL: fileURL).relativePath)
                ?? lexicalRelativePath
            if let exact = editableNodes.first(where: { ExactSourceText.matches($0.relativePath, targetPath) }) {
                return exact.id
            }
            let foldedTarget = targetPath.precomposedStringWithCanonicalMapping.lowercased()
            for node in editableNodes where
                node.relativePath.precomposedStringWithCanonicalMapping.lowercased() == foldedTarget
            {
                guard let candidateURL = try? rootAuthority.location(relativePath: node.relativePath).fileURL,
                      let location = try? rootAuthority.canonicalizedLocation(forFileURL: candidateURL)
                else { continue }
                if ExactSourceText.matches(location.relativePath, targetPath) { return node.id }
            }
            return nil
        }.value

        if let matchingNodeID { return .present(nodeID: matchingNodeID) }
        guard let currentLocation else { return .unrelated }
        let status = await Task.detached(priority: .utility) {
            WorkspaceNoFollowFileInspector.status(at: currentLocation)
        }.value
        switch status {
        case .missing: return .missing(session: session, key: key)
        case .regular: return .unrelated
        case .symbolicLink: throw WorkspaceAnchoredFileSystemError.symbolicLink
        case .notRegularFile: throw WorkspaceAnchoredFileSystemError.notRegularFile
        case .unreadable: throw WorkspaceAnchoredFileSystemError.unreadable
        }
    }
}
