import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

struct PreparedWorkspaceNodeSelection: Sendable {
    let nodeID: WorkspaceFileNode.ID, generation: UInt64, location: FSLocation
    let read: PreparedEditorImageAssetDocumentRead, sessionState: WorkspaceNodeSelectionSessionState
}

struct WorkspaceNodeSelectionSessionState: Sendable, Equatable {
    let session: DocumentSession?, version: Int?, isDirty: Bool?
    let boundIdentity: WSFileID?, boundSHA256Digest: String?
    let lifecycleGeneration: UInt64?, diskEventGeneration: UInt64?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.session === rhs.session && lhs.version == rhs.version && lhs.isDirty == rhs.isDirty
            && lhs.boundIdentity == rhs.boundIdentity && lhs.boundSHA256Digest == rhs.boundSHA256Digest
            && lhs.lifecycleGeneration == rhs.lifecycleGeneration && lhs.diskEventGeneration == rhs.diskEventGeneration
    }
}

private struct SidebarMutationTarget {
    let tree: WorkspaceFileTree, node: WorkspaceFileNode, expectation: ItemExp
    let rootAuthority: FSRootAuthority, sourceParentExpectation: ItemExp
}

@MainActor extension AppState {
    func toggleShowAllFiles() {
        windowState.showAllFiles.toggle(); refreshWorkspaceAfterFileSystemChange()
    }

    func refreshWorkspaceAfterFileSystemChange(fileID: StaticString = #fileID, line: UInt = #line) {
        refreshWorkspaceAfterNamespaceMutation(using: nil, inspectManagedSessions: true, fileID: fileID, line: line)
    }

    func refreshWorkspaceAfterNamespaceMutation(
        using retainedAuthority: FSRootAuthority?, inspectManagedSessions: Bool,
        fileID: StaticString = #fileID, line: UInt = #line
    ) {
        let rctx = workspaceRootContext
        guard registry.workspaceMutationNamespaceDepth == 0 else {
            rctx.workspaceMutationRefreshPending = true
            rctx.workspaceMutationExternalRefreshPending = rctx.workspaceMutationExternalRefreshPending
                || inspectManagedSessions
            guard retainedAuthority == nil,
                  let auth = rctx.workspaceMutationRefreshRootAuthority ?? rctx.workspaceSearchRootAuthority
            else { return }
            rctx.workspaceMutationRefreshRootAuthority = auth
            managedWorkspaceSessions(rootAuthority: auth).filter { !registry[$0].hasIndeterminateMutation }.forEach {
                let id = ObjectIdentifier($0)
                registry.set(\.hasMutationWriteFence, true, for: id); _ = advanceExternalDiskEventGeneration(for: $0)
                registry.cancelExternalDiskInspectionTask(for: id); supersedeExternalResolutionRead(for: $0)
            }
            return
        }
        guard let workspaceRootURL else {
            if inspectManagedSessions { handleCurrentDocumentExternalChange(fileID: fileID, line: line) }; return
        }
        if inspectManagedSessions {
            let curAuth = rctx.workspaceSearchRootAuthority
            let matches = retainedAuthority.map { $0 == curAuth }
                ?? (rctx.workspaceInstalledCaptureGeneration == rctx.workspaceGeneration)
            if let matchingAuth = matches ? curAuth : nil {
                for managedWorkspaceSession in managedWorkspaceSessions(rootAuthority: matchingAuth) {
                    handleExternalChange(for: managedWorkspaceSession, fileID: fileID, line: line)
                }
            } else { handleCurrentDocumentExternalChange(fileID: fileID, line: line) }
        }
        scheduleWorkspaceReload(root: workspaceRootURL, selectFirstIfNeeded: false,
                                errorTitle: "Could Not Refresh Workspace")
    }

    private func managedWorkspaceSessions(rootAuthority: FSRootAuthority) -> [DocumentSession] {
        workspaceMutationManagedSessions().filter {
            retainedManagedSessionLocation(for: $0)?.rootAuthority == rootAuthority
                || retainedWorkspaceFileLocation(for: $0)?.rootAuthority == rootAuthority
        }.sorted {
            (sessionStateURL(for: $0)?.absoluteString ?? "").utf8
                .lexicographicallyPrecedes((sessionStateURL(for: $1)?.absoluteString ?? "").utf8)
        }
    }

    func setWorkspaceNodeExpanded(_ isExpanded: Bool, id nodeID: WorkspaceFileNode.ID) {
        workspaceTree?.setExpanded(isExpanded, for: nodeID)
    }

    func createWorkspaceFile(named name: String, inDirectoryID directoryID: WorkspaceFileNode.ID?) {
        performWorkspaceCreation(named: name, kind: .file, directoryID: directoryID)
    }

    func createWorkspaceFolder(named name: String, inDirectoryID directoryID: WorkspaceFileNode.ID?) {
        performWorkspaceCreation(named: name, kind: .folder, directoryID: directoryID)
    }

    private func resolvedSidebarMutationTarget(id nodeID: WorkspaceFileNode.ID) -> SidebarMutationTarget? {
        guard let tree = workspaceTree, let node = tree.node(id: nodeID), let exp = node.mutationExpectation,
              let rootAuth = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration
        else { return nil }
        let comps = editorImagePathComps(node.relativePath); guard !comps.isEmpty else { return nil }
        let parentPath = comps.dropLast().joined(separator: "/")
        let srcParent: ItemExp? = if parentPath.isEmpty {
            rootAuth.directoryMutationExpectation
        } else if let pNode = firstNode(in: tree.root, relativePath: parentPath), pNode.isDirectory {
            pNode.mutationExpectation
        } else { nil }
        guard let srcParent else { return nil }
        return .init(tree: tree, node: node, expectation: exp,
                     rootAuthority: rootAuth, sourceParentExpectation: srcParent)
    }

    func renameWorkspaceItem(id nodeID: WorkspaceFileNode.ID, to newName: String) {
        guard let target = resolvedSidebarMutationTarget(id: nodeID) else { return }
        presentError(title: "Could Not Rename Item") {
            try renameWorkspaceItem(at: target.rootAuthority.location(relativePath: target.node.relativePath),
                                    to: newName, expecting: target.expectation,
                                    sourceParentExpectation: target.sourceParentExpectation)
        }
    }

    func moveWorkspaceItem(id nodeID: WorkspaceFileNode.ID, toDirectoryID directoryID: WorkspaceFileNode.ID) {
        guard let target = resolvedSidebarMutationTarget(id: nodeID),
              let dstNode = target.tree.node(id: directoryID), dstNode.isDirectory,
              let dstParent = dstNode.relativePath.isEmpty
              ? target.rootAuthority.directoryMutationExpectation : dstNode.mutationExpectation else { return }
        presentError(title: "Could Not Move Item") {
            try moveWorkspaceItem(at: target.rootAuthority.location(relativePath: target.node.relativePath),
                                  toDirectoryRelativePath: dstNode.relativePath, expecting: target.expectation,
                                  sourceParentExpectation: target.sourceParentExpectation,
                                  destinationParentExpectation: dstParent)
        }
    }

    func trashWorkspaceItem(id nodeID: WorkspaceFileNode.ID) {
        guard let target = resolvedSidebarMutationTarget(id: nodeID),
              let source = try? target.rootAuthority.location(relativePath: target.node.relativePath) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await trashWorkspaceItem(at: source, expecting: target.expectation,
                                             sourceParentExpectation: target.sourceParentExpectation)
            } catch { present(error, title: "Could Not Move to Trash") }
        }
    }

    func open(url: URL, rememberAsLastOpened: Bool, preserveWorkspace: Bool) throws {
        try refuseWindowFileOpenIfNeeded(); try validateWorkspaceMutationRecoveryStoresLoaded(at: url)
        if try SecurityScopedAccess.withAccess(to: url, { try Self.isDirectory(url) }) {
            try openWorkspace(url: url, rememberAsLastOpened: rememberAsLastOpened); return
        }
        guard FileKind(url: url) != nil else { throw AppStateError.unsupportedFile(url) }
        if preserveWorkspace { try activateFileSession(url: url) } else {
            let loc = try FSLocation(fileURL: url), key = loc.fileURL
            let warmMatch = registry.warmSession(at: key).map {
                retainedManagedSessionLocation(for: $0) == loc && isPreservedForAnotherWindow($0)
            } == true
            var replacement: (FSLocation, PreparedEditorImageAssetDocumentRead)?
            if !warmMatch, retiredSessionMatch(for: key, matching: loc) == nil {
                let read = try prepareEditorImageAssetDocumentRead(fileStore: registry.fileStore, at: loc)
                if registry.warmSession(at: key) == nil, sessionStateURL(for: shownSession)?.matchesPath(key) != true {
                    replacement = (loc, read)
                }
            }
            try closeWorkspaceForReplacement(); try activateFileSession(url: url, preparedRead: replacement)
        }
        if rememberAsLastOpened { rememberLastOpenedFile(url); rememberRecentItem(url) }
    }

    func openWorkspaceFile(_ url: URL) {
        presentError(title: "Could Not Open File") {
            try refuseWindowFileOpenIfNeeded(); try validateWorkspaceMutationRecoveryStoresLoaded(at: url)
            if workspaceRootURL != nil {
                guard let rootAuth = workspaceRootContext.workspaceSearchRootAuthority,
                      workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext
                          .workspaceGeneration
                else { throw WSFSError.namespaceChanged }
                try activateAnchoredFileSession(at: rootAuth.canonicalizedLocation(forFileURL: url))
                synchronizeWorkspaceTreeSelection(for: shownSession, revealingAncestors: true)
            } else { try activateFileSession(url: url) }
        }
    }

    #if DEBUG
        func openDebugUITestWorkspaceFixture(_ url: URL) {
            presentError(title: "Could Not Open UI Test Fixture") {
                try open(url: url, rememberAsLastOpened: false, preserveWorkspace: false)
            }
        }
    #endif

    func saveCurrentDocument() throws {
        try save(session: shownSession)
    }

    @discardableResult func selectWorkspaceNode(
        id nodeID: WorkspaceFileNode.ID, requestingEditorFocus: Bool = true
    ) -> Bool {
        guard let loc = workspaceNodeSelectionLocation(id: nodeID) else { return false }
        do {
            try validateWorkspaceMutationRecoveryStoresLoaded(at: loc.fileURL)
            let state = workspaceNodeSelectionSessionState(at: loc)
            let read = try prepareEditorImageAssetDocumentRead(fileStore: registry.fileStore, at: loc)
            let prep = PreparedWorkspaceNodeSelection(nodeID: nodeID,
                                                      generation: workspaceRootContext.workspaceGeneration,
                                                      location: loc, read: read, sessionState: state)
            return try commitWorkspaceNodeSelection(prep, requestingEditorFocus: requestingEditorFocus)
        } catch { present(error, title: "Could Not Open File"); return false }
    }

    func prepareWorkspaceNodeSelection(
        id nodeID: WorkspaceFileNode.ID, beforeRead: (@Sendable () -> Void)? = nil
    ) async throws -> PreparedWorkspaceNodeSelection? {
        guard let loc = workspaceNodeSelectionLocation(id: nodeID) else { return nil }
        try validateWorkspaceMutationRecoveryStoresLoaded(at: loc.fileURL)
        let gen = workspaceRootContext.workspaceGeneration
        let state = workspaceNodeSelectionSessionState(at: loc), fileStore = registry.fileStore
        return try await cancellableDetachedOp(priority: .userInitiated) {
            beforeRead?(); try Task.checkCancellation()
            let read = try prepareEditorImageAssetDocumentRead(fileStore: fileStore, at: loc)
            return .init(nodeID: nodeID, generation: gen, location: loc, read: read, sessionState: state)
        }
    }

    @discardableResult func commitWorkspaceNodeSelection(
        _ prepared: PreparedWorkspaceNodeSelection,
        requestingEditorFocus: Bool
    ) throws -> Bool {
        guard prepared.generation == workspaceRootContext.workspaceGeneration,
              workspaceRootContext.workspaceInstalledCaptureGeneration == prepared.generation,
              let loc = workspaceNodeSelectionLocation(id: prepared.nodeID), loc == prepared.location,
              workspaceNodeSelectionSessionState(at: loc) == prepared.sessionState else { return false }
        let res = prepared.read.result
        let activation = try prepareAnchoredFileSessionActivation(
            file: res.file, at: loc, metadata: res.metadata,
            sha256Digest: res.sha256Digest, preparedImageAssetAuthority: prepared.read.preparedAuthority
        )
        WorkspaceSelectionFocus.$requestsEditorFocus.withValue(requestingEditorFocus) {
            commitAnchoredFileSessionActivation(activation)
        }
        workspaceTree?.selectNode(id: prepared.nodeID); return true
    }

    private func workspaceNodeSelectionSessionState(at loc: FSLocation) -> WorkspaceNodeSelectionSessionState {
        let ses = registry.warmSession(at: loc.fileURL) ?? registry[loc.fileURL].retiredSession?.session
        let binding = ses.flatMap { anchoredSessionFileBinding(for: $0) }
        return .init(
            session: ses, version: ses?.version, isDirty: ses?.isDirty,
            boundIdentity: binding?.identity, boundSHA256Digest: binding?.sha256Digest,
            lifecycleGeneration: ses.map { currentSessionLifecycleGeneration(for: $0) },
            diskEventGeneration: ses.map { currentExternalDiskEventGeneration(for: $0) }
        )
    }

    private func workspaceNodeSelectionLocation(id nodeID: WorkspaceFileNode.ID) -> FSLocation? {
        guard let node = workspaceTree?.node(id: nodeID), node.isEditableMarkdown,
              let rootAuth = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration
        else { return nil }
        return try? rootAuth.location(relativePath: node.relativePath)
    }

    static func isDirectory(_ url: URL) throws -> Bool {
        try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
    }

    static func isDescendant(_ url: URL, of directory: URL) -> Bool {
        let cand = url.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        let root = WorkspaceRootContainment.normalizedDirectoryPath(
            directory.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        )
        return cand == root || cand.hasPrefix(root == "/" ? root : "\(root)/")
    }
}
