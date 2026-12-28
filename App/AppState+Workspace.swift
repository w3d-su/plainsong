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
    let boundIdentity: WorkspaceFileSystemIdentity?, boundSHA256Digest: String?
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

@MainActor
extension AppState {
    func toggleShowAllFiles() {
        windowState.showAllFiles.toggle(); refreshWorkspaceAfterFileSystemChange()
    }

    func refreshWorkspaceAfterFileSystemChange(fileID: StaticString = #fileID, line: UInt = #line) {
        guard registry.workspaceMutationNamespaceDepth == 0 else {
            workspaceRootContext.workspaceMutationRefreshPending = true
            workspaceRootContext.workspaceMutationExternalRefreshPending = true
            if workspaceRootContext.workspaceMutationRefreshRootAuthority == nil {
                workspaceRootContext.workspaceMutationRefreshRootAuthority = workspaceRootContext
                    .workspaceSearchRootAuthority
            }
            if let auth = workspaceRootContext.workspaceMutationRefreshRootAuthority
                ?? workspaceRootContext.workspaceSearchRootAuthority
            { supersedeManagedWorkspaceSessionsExternalWork(rootAuthority: auth) }
            return
        }
        guard let workspaceRootURL else { handleCurrentDocumentExternalChange(fileID: fileID, line: line); return }
        if let auth = workspaceRootContext.workspaceSearchRootAuthority,
           workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration
        {
            handleManagedWorkspaceSessionsExternalChange(rootAuthority: auth, fileID: fileID, line: line)
        } else { handleCurrentDocumentExternalChange(fileID: fileID, line: line) }
        scheduleWorkspaceReload(
            root: workspaceRootURL,
            selectFirstIfNeeded: false,
            errorTitle: "Could Not Refresh Workspace"
        )
    }

    func refreshWorkspaceAfterNamespaceMutation(
        using retainedRootAuthority: FSRootAuthority, inspectManagedSessions: Bool,
        fileID: StaticString = #fileID, line: UInt = #line
    ) {
        guard registry.workspaceMutationNamespaceDepth == 0 else {
            workspaceRootContext.workspaceMutationRefreshPending = true
            workspaceRootContext.workspaceMutationExternalRefreshPending =
                workspaceRootContext.workspaceMutationExternalRefreshPending || inspectManagedSessions
            return
        }
        guard let workspaceRootURL else {
            if inspectManagedSessions { handleCurrentDocumentExternalChange(fileID: fileID, line: line) }
            return
        }
        if inspectManagedSessions {
            if workspaceRootContext.workspaceSearchRootAuthority == retainedRootAuthority {
                handleManagedWorkspaceSessionsExternalChange(
                    rootAuthority: retainedRootAuthority, fileID: fileID, line: line
                )
            } else { handleCurrentDocumentExternalChange(fileID: fileID, line: line) }
        }
        scheduleWorkspaceReload(
            root: workspaceRootURL,
            selectFirstIfNeeded: false,
            errorTitle: "Could Not Refresh Workspace"
        )
    }

    private func handleManagedWorkspaceSessionsExternalChange(
        rootAuthority: FSRootAuthority, fileID: StaticString = #fileID, line: UInt = #line
    ) {
        for session in managedWorkspaceSessions(rootAuthority: rootAuthority) {
            handleExternalChange(for: session, fileID: fileID, line: line)
        }
    }

    private func supersedeManagedWorkspaceSessionsExternalWork(rootAuthority: FSRootAuthority) {
        for session in managedWorkspaceSessions(rootAuthority: rootAuthority) {
            let id = ObjectIdentifier(session); guard !registry[id].hasIndeterminateMutation else { continue }
            registry.setMutationWriteFence(true, for: id); _ = advanceExternalDiskEventGeneration(for: session)
            registry.cancelExternalDiskInspectionTask(for: id); supersedeExternalResolutionRead(for: session)
        }
    }

    private func managedWorkspaceSessions(rootAuthority: FSRootAuthority) -> [DocumentSession] {
        workspaceMutationManagedSessions().filter { session in
            if retainedManagedSessionLocation(for: session)?.rootAuthority == rootAuthority { return true }
            if case let .proven(proof)? = registry[session].unanchoredOwnershipProof {
                return proof.installedWorkspaceLocation?.rootAuthority == rootAuthority
            }
            return false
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
              let srcParent = workspaceMutationParentExpectation(
                  for: node.relativePath,
                  tree: tree,
                  rootAuthority: rootAuth
              ),
              workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration
        else { return nil }
        return .init(
            tree: tree,
            node: node,
            expectation: exp,
            rootAuthority: rootAuth,
            sourceParentExpectation: srcParent
        )
    }

    func renameWorkspaceItem(id nodeID: WorkspaceFileNode.ID, to newName: String) {
        guard let target = resolvedSidebarMutationTarget(id: nodeID) else { return }
        presentError(title: "Could Not Rename Item") {
            try renameWorkspaceItem(
                at: target.rootAuthority.location(relativePath: target.node.relativePath), to: newName,
                expecting: target.expectation, sourceParentExpectation: target.sourceParentExpectation
            )
        }
    }

    func moveWorkspaceItem(id nodeID: WorkspaceFileNode.ID, toDirectoryID directoryID: WorkspaceFileNode.ID) {
        guard let target = resolvedSidebarMutationTarget(id: nodeID),
              let dstNode = target.tree.node(id: directoryID), dstNode.isDirectory,
              let dstParent = dstNode.relativePath.isEmpty
              ? target.rootAuthority.directoryMutationExpectation : dstNode.mutationExpectation
        else { return }
        presentError(title: "Could Not Move Item") {
            try moveWorkspaceItem(
                at: target.rootAuthority.location(relativePath: target.node.relativePath),
                toDirectoryRelativePath: dstNode.relativePath, expecting: target.expectation,
                sourceParentExpectation: target.sourceParentExpectation, destinationParentExpectation: dstParent
            )
        }
    }

    func trashWorkspaceItem(id nodeID: WorkspaceFileNode.ID) {
        guard let target = resolvedSidebarMutationTarget(id: nodeID),
              let source = try? target.rootAuthority.location(relativePath: target.node.relativePath)
        else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await trashWorkspaceItem(
                    at: source, expecting: target.expectation, sourceParentExpectation: target.sourceParentExpectation
                )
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
            let replacement = try prepareReplacementFileRead(url: url)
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
                else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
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

    // MARK: - Sidebar Node Selection

    @discardableResult
    func selectWorkspaceNode(id nodeID: WorkspaceFileNode.ID, requestingEditorFocus: Bool = true) -> Bool {
        guard let location = workspaceNodeSelectionLocation(id: nodeID) else { return false }
        do {
            try validateWorkspaceMutationRecoveryStoresLoaded(at: location.fileURL)
            let state = workspaceNodeSelectionSessionState(at: location)
            let read = try prepareEditorImageAssetDocumentRead(fileStore: registry.fileStore, at: location)
            return try commitWorkspaceNodeSelection(
                .init(
                    nodeID: nodeID, generation: workspaceRootContext.workspaceGeneration,
                    location: location, read: read, sessionState: state
                ),
                requestingEditorFocus: requestingEditorFocus
            )
        } catch { present(error, title: "Could Not Open File"); return false }
    }

    func prepareWorkspaceNodeSelection(
        id nodeID: WorkspaceFileNode.ID, beforeRead: (@Sendable () -> Void)? = nil
    ) async throws -> PreparedWorkspaceNodeSelection? {
        guard let location = workspaceNodeSelectionLocation(id: nodeID) else { return nil }
        try validateWorkspaceMutationRecoveryStoresLoaded(at: location.fileURL)
        let (gen, state, fileStore) = (
            workspaceRootContext.workspaceGeneration, workspaceNodeSelectionSessionState(at: location),
            registry.fileStore
        )
        return try await withThrowingTaskGroup(of: PreparedWorkspaceNodeSelection.self) { group in
            group.addTask(priority: .userInitiated) {
                try Task.checkCancellation(); beforeRead?(); try Task.checkCancellation()
                let read = try prepareEditorImageAssetDocumentRead(fileStore: fileStore, at: location)
                try Task.checkCancellation()
                return .init(nodeID: nodeID, generation: gen, location: location, read: read, sessionState: state)
            }
            return try await group.next()
        }
    }

    @discardableResult
    func commitWorkspaceNodeSelection(_ prepared: PreparedWorkspaceNodeSelection,
                                      requestingEditorFocus: Bool) throws -> Bool
    {
        guard prepared.generation == workspaceRootContext.workspaceGeneration,
              workspaceRootContext.workspaceInstalledCaptureGeneration == prepared.generation,
              let loc = workspaceNodeSelectionLocation(id: prepared.nodeID), loc == prepared.location,
              workspaceNodeSelectionSessionState(at: loc) == prepared.sessionState
        else { return false }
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

    private func workspaceNodeSelectionSessionState(at location: FSLocation) -> WorkspaceNodeSelectionSessionState {
        let session = registry.warmSession(at: location.fileURL) ?? registry[location.fileURL].retiredSession?.session
        let binding = session.flatMap { anchoredSessionFileBinding(for: $0) }
        return .init(
            session: session, version: session?.version, isDirty: session?.isDirty,
            boundIdentity: binding?.identity, boundSHA256Digest: binding?.sha256Digest,
            lifecycleGeneration: session.map { currentSessionLifecycleGeneration(for: $0) },
            diskEventGeneration: session.map { currentExternalDiskEventGeneration(for: $0) }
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
        let candPath = url.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        let rootPath = normalizedDirectoryPath(directory.standardizedFileURL.resolvingSymlinksInPath()
            .path(percentEncoded: false))
        let prefix = rootPath == "/" ? rootPath : "\(rootPath)/"
        return candPath == rootPath || candPath.hasPrefix(prefix)
    }

    static func normalizedDirectoryPath(_ path: String) -> String {
        guard path != "/" else { return path }
        var norm = path; while norm.hasSuffix("/") {
            norm.removeLast()
        }; return norm
    }

    static func workspaceRelativePath(for url: URL, root: URL) -> String? {
        try? WorkspaceRootContainment.relativePath(for: url, rootURL: root)
    }
}
