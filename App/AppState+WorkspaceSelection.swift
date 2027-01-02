import Foundation
import MarkdownCore
import WorkspaceKit

struct PreparedWorkspaceNodeSelection: Sendable {
    let nodeID: WorkspaceFileNode.ID
    let generation: UInt64
    let row: WorkspaceNodeSelectionRow
    let location: WorkspaceFileSystemLocation
    let read: PreparedEditorImageAssetDocumentRead
    let sessionState: WorkspaceNodeSelectionSessionState
}

struct WorkspaceNodeSelectionRow: Sendable, Equatable {
    let location: WorkspaceFileSystemLocation
    let isSymbolicLink: Bool

    /// The file the row opens: itself, or a link's target, which must be inside the folder.
    func openedLocation() throws -> WorkspaceFileSystemLocation {
        guard isSymbolicLink else { return location }
        return try location.rootAuthority.canonicalizedLocation(forFileURL: location.fileURL)
    }
}

struct WorkspaceNodeSelectionSessionState: Sendable, Equatable {
    let session: DocumentSession?
    let version: Int?
    let isDirty: Bool?
    let boundIdentity: WorkspaceFileSystemIdentity?
    let boundSHA256Digest: String?
    let lifecycleGeneration: UInt64?
    let diskEventGeneration: UInt64?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.session === rhs.session && lhs.version == rhs.version && lhs.isDirty == rhs.isDirty
            && lhs.boundIdentity == rhs.boundIdentity && lhs.boundSHA256Digest == rhs.boundSHA256Digest
            && lhs.lifecycleGeneration == rhs.lifecycleGeneration
            && lhs.diskEventGeneration == rhs.diskEventGeneration
    }
}

@MainActor
extension AppState {
    /// Menu/jump-bar callers retain synchronous activation. Publish the row only after
    /// the file was actually opened, so a read failure leaves the previous file selected.
    @discardableResult
    func selectWorkspaceNode(
        id nodeID: WorkspaceFileNode.ID,
        requestingEditorFocus: Bool = true
    ) -> Bool {
        guard let row = workspaceNodeSelectionRow(id: nodeID) else { return false }
        do {
            let location = try row.openedLocation()
            try validateWorkspaceMutationRecoveryStoresLoaded(at: location.fileURL)
            let sessionState = workspaceNodeSelectionSessionState(at: location)
            let read = try prepareEditorImageAssetDocumentRead(fileStore: registry.fileStore, at: location)
            return try commitWorkspaceNodeSelection(
                PreparedWorkspaceNodeSelection(
                    nodeID: nodeID, generation: workspaceRootContext.workspaceGeneration, row: row,
                    location: location, read: read, sessionState: sessionState
                ),
                requestingEditorFocus: requestingEditorFocus
            )
        } catch {
            present(error, title: "Could Not Open File")
            return false
        }
    }

    /// Files-list reads must not block the main actor. The returned preparation carries
    /// the capture generation; commit rechecks it after this suspension before publishing.
    func prepareWorkspaceNodeSelection(
        id nodeID: WorkspaceFileNode.ID,
        beforeRead: (@Sendable () -> Void)? = nil
    ) async throws -> PreparedWorkspaceNodeSelection? {
        guard let row = workspaceNodeSelectionRow(id: nodeID) else { return nil }
        let generation = workspaceRootContext.workspaceGeneration
        let location = if row.isSymbolicLink {
            try await Task.detached(priority: .userInitiated) { try row.openedLocation() }.value
        } else {
            row.location
        }
        try validateWorkspaceMutationRecoveryStoresLoaded(at: location.fileURL)
        let sessionState = workspaceNodeSelectionSessionState(at: location)
        let fileStore = registry.fileStore
        return try await withThrowingTaskGroup(of: PreparedWorkspaceNodeSelection.self) { group in
            group.addTask(priority: .userInitiated) {
                try Task.checkCancellation()
                beforeRead?()
                try Task.checkCancellation()
                let read = try prepareEditorImageAssetDocumentRead(fileStore: fileStore, at: location)
                try Task.checkCancellation()
                return PreparedWorkspaceNodeSelection(
                    nodeID: nodeID, generation: generation, row: row,
                    location: location, read: read, sessionState: sessionState
                )
            }
            return try await group.next()
        }
    }

    @discardableResult
    func commitWorkspaceNodeSelection(
        _ prepared: PreparedWorkspaceNodeSelection,
        requestingEditorFocus: Bool
    ) throws -> Bool {
        guard prepared.generation == workspaceRootContext.workspaceGeneration,
              workspaceRootContext.workspaceInstalledCaptureGeneration == prepared.generation,
              workspaceNodeSelectionRow(id: prepared.nodeID) == prepared.row,
              workspaceNodeSelectionSessionState(at: prepared.location) == prepared.sessionState
        else {
            return false
        }
        let result = prepared.read.result
        let activation = try prepareAnchoredFileSessionActivation(
            file: result.file,
            at: prepared.location,
            metadata: result.metadata,
            sha256Digest: result.sha256Digest,
            preparedImageAssetAuthority: prepared.read.preparedAuthority
        )
        WorkspaceSelectionFocus.$requestsEditorFocus.withValue(requestingEditorFocus) {
            commitAnchoredFileSessionActivation(activation)
        }
        var selectedID = prepared.nodeID
        if prepared.row.isSymbolicLink, let tree = workspaceTree,
           let target = firstNode(in: tree.root, relativePath: prepared.location.relativePath)
        {
            selectedID = target.id
        }
        workspaceTree?.selectNode(id: selectedID)
        return true
    }

    private func workspaceNodeSelectionSessionState(
        at location: WorkspaceFileSystemLocation
    ) -> WorkspaceNodeSelectionSessionState {
        let session = registry.warmSession(at: location.fileURL)
            ?? registry.table[url: location.fileURL].retiredSession?.session
        let binding = session.flatMap { anchoredSessionFileBinding(for: $0) }
        return WorkspaceNodeSelectionSessionState(
            session: session,
            version: session?.version,
            isDirty: session?.isDirty,
            boundIdentity: binding?.identity,
            boundSHA256Digest: binding?.sha256Digest,
            lifecycleGeneration: session.map { currentSessionLifecycleGeneration(for: $0) },
            diskEventGeneration: session.map { currentExternalDiskEventGeneration(for: $0) }
        )
    }

    private func workspaceNodeSelectionRow(id nodeID: WorkspaceFileNode.ID) -> WorkspaceNodeSelectionRow? {
        guard let node = workspaceTree?.node(id: nodeID),
              node.isEditableMarkdown,
              let rootAuthority = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration,
              let location = try? rootAuthority.location(relativePath: node.relativePath)
        else {
            return nil
        }
        return WorkspaceNodeSelectionRow(location: location, isSymbolicLink: node.isSymbolicLink)
    }
}
