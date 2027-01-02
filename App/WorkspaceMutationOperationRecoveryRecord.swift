import Foundation
import WorkspaceKit

struct WorkspaceMutationOperationRecoveryRecord: WorkspaceMutationRecoveryRecord, Equatable {
    static let recoveryDirectoryName = "WorkspaceMutationOperationRecovery"

    struct Expectation: Codable, Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let kind: WorkspaceFileSystemItemKind

        init(device: UInt64, inode: UInt64, kind: WorkspaceFileSystemItemKind) {
            self.device = device
            self.inode = inode
            self.kind = kind
        }

        init(_ expectation: WorkspaceItemMutationExpectation) {
            device = expectation.identity.device
            inode = expectation.identity.inode
            kind = expectation.kind
        }

        var runtimeValue: WorkspaceItemMutationExpectation {
            WorkspaceItemMutationExpectation(
                identity: WorkspaceFileSystemIdentity(device: device, inode: inode),
                kind: kind
            )
        }
    }

    enum Payload: Codable, Equatable, Sendable {
        case creation(Creation)
        case relocation(Relocation)
        case trash(Trash)
    }

    enum CreationKind: String, Codable, Sendable { case file, folder }
    enum CreationPublicationPhase: String, Codable, Equatable, Sendable { case planned, prepared, committedCleanup }
    enum CreationRecoveryState: Codable, Equatable, Sendable {
        case none, removalIndeterminate(relativePath: String), retained(relativePath: String), unknown
    }

    enum RelocationSessionCommitPhase: String, Codable, Equatable, Sendable {
        case pendingSessionCommit, committedCleanup
    }

    enum TrashSessionCommitPhase: String, Codable, Equatable, Sendable {
        case pendingSessionCommit, committedCleanup
    }

    enum TrashCleanupState: Codable, Equatable, Sendable {
        case notCreated, removalIndeterminate(relativePath: String), removed
    }

    struct Creation: Codable, Equatable, Sendable {
        let destinationRelativePath: String
        let kind: CreationKind
        var parentExpectation: Expectation?
        /// Exact publication slot authority. The bookmark names the original destination
        /// parent and the leaf preserves the literal spelling selected by the user.
        var destinationParentBookmarkData: Data?
        var destinationParentDisplayURL: URL?
        var destinationLeafName: String?
        var destinationParentAuthorityExpectation: Expectation?
        /// Optional for backward-compatible decoding. Absence is an unknown publication phase
        /// and must never be inferred from `isPlanned` or filesystem observation.
        var publicationPhase: CreationPublicationPhase?
        var isPlanned: Bool?
        let expectedCreatedItem: Expectation?
        /// Restart-durable authority for the prepared artifact. This bookmark is captured and
        /// resolved before WorkspaceKit is allowed to publish the staging entry.
        var createdItemBookmarkData: Data?
        var createdItemDisplayURL: URL?
        let reason: WorkspaceItemMutationFailure
        let recoveryState: CreationRecoveryState
        let recoveryExpectation: Expectation?
        let publicationSourceRelativePath: String?
        let actualPublishedExpectation: Expectation?

        var destinationLocatorParentExpectation: Expectation? {
            destinationParentAuthorityExpectation ?? parentExpectation
        }
    }

    struct Relocation: Codable, Equatable, Sendable {
        let sourceRelativePath: String
        let destinationRelativePath: String
        let expectation: Expectation
        let sourceParentExpectation: Expectation
        let destinationParentExpectation: Expectation
        /// Exact source slot authority: a parent bookmark plus literal leaf name. The display
        /// URL is diagnostics only. The optional expectation can diverge from the operation's
        /// original source parent as recovery alternates which retained slot owns the item.
        var sourceParentBookmarkData: Data?
        var sourceParentDisplayURL: URL?
        var sourceLeafName: String?
        var sourceParentAuthorityExpectation: Expectation?
        /// Restart-durable authority for the exact destination parent captured before
        /// publication. The display URL is diagnostics/UI only and must never be used to
        /// reconstruct filesystem authority when the bookmark is unavailable.
        var destinationParentBookmarkData: Data?
        var destinationParentDisplayURL: URL?
        /// Literal final component paired with `destinationParentBookmarkData`. Keeping the
        /// leaf separate avoids re-parsing a stale root-relative display path after the parent
        /// moves outside the workspace.
        var destinationLeafName: String?
        var destinationParentAuthorityExpectation: Expectation?
        /// Supplementary relocated-item identity. Hard links mean this cannot be the sole
        /// mutation authority; recovery must use a validated parent bookmark plus literal leaf.
        var relocatedItemBookmarkData: Data?
        var relocatedItemDisplayURL: URL?
        /// Optional only for backward-compatible decoding. Absence is an unknown commit phase,
        /// never evidence that the session commit is still pending.
        var sessionCommitPhase: RelocationSessionCommitPhase?
        let reason: WorkspaceItemMutationFailure
        let actualMovedExpectation: Expectation?

        var sourceLocatorParentExpectation: Expectation {
            sourceParentAuthorityExpectation ?? sourceParentExpectation
        }

        var destinationLocatorParentExpectation: Expectation {
            destinationParentAuthorityExpectation ?? destinationParentExpectation
        }
    }

    struct Trash: Codable, Equatable, Sendable {
        let sourceRelativePath: String
        let expectation: Expectation
        let sourceParentExpectation: Expectation
        /// Exact original source slot authority. Recovery may inspect an item bookmark as
        /// supplementary identity evidence, but mutation requires this parent bookmark plus the
        /// literal leaf spelling so a hard-link alias cannot redirect the operation.
        var sourceParentBookmarkData: Data?
        var sourceParentDisplayURL: URL?
        var sourceLeafName: String?
        var sourceParentAuthorityExpectation: Expectation?
        /// Restart-durable authority for the expected item while an automatic recovery rename
        /// is in flight. The URL is diagnostics only; bookmark resolution and exact identity
        /// validation are required before this locator can authorize reconciliation.
        var expectedItemBookmarkData: Data?
        var expectedItemDisplayURL: URL?
        /// Optional for backward-compatible decoding. Absence is an unknown commit phase and
        /// must never be inferred to mean that the App session commit is still pending.
        var sessionCommitPhase: TrashSessionCommitPhase?
        let reason: WorkspaceItemMutationFailure
        let recoveryRelativePath: String?
        var reportedTrashURL: URL?
        var reportedTrashBookmarkData: Data?
        let cleanupState: TrashCleanupState
        let actualStagedExpectation: Expectation?
        let actualStagedEntryRecoveryRelativePath: String?

        var sourceLocatorParentExpectation: Expectation {
            sourceParentAuthorityExpectation ?? sourceParentExpectation
        }
    }

    let id: UUID
    let updatedAt: Date
    let rootBookmarkData: Data
    let rootDisplayURL: URL
    let rootExpectation: Expectation
    let payload: Payload
    let textRecoveryRecords: [WorkspaceMutationTextRecoveryRecord]

    var operation: WorkspaceMutationRecoveryOperation {
        switch payload {
        case .creation: .creation
        case .relocation: .relocation
        case .trash: .trash
        }
    }

    var sourceURL: URL {
        let relativePath: String = switch payload {
        case let .creation(creation): creation.destinationRelativePath
        case let .relocation(relocation): relocation.sourceRelativePath
        case let .trash(trash): trash.sourceRelativePath
        }
        return rootDisplayURL.appendingPathComponent(relativePath, isDirectory: false)
    }

    /// Display-root candidates are only an App ownership reservation until the bookmark is
    /// restored. They are never filesystem authority, but they prevent a new mutation from
    /// claiming a path that an unloaded or unavailable recovery record still owns.
    var workspaceOwnedCandidateDisplayURLs: [URL] {
        var relativePaths: [String] = []
        var retained: [URL] = []
        switch payload {
        case let .creation(creation):
            relativePaths = [creation.destinationRelativePath]
            if case let .removalIndeterminate(path) = creation.recoveryState { relativePaths.append(path) }
            if case let .retained(path) = creation.recoveryState { relativePaths.append(path) }
            if let source = creation.publicationSourceRelativePath { relativePaths.append(source) }
            if let item = creation.createdItemDisplayURL { retained.append(item) }
            if let dir = creation.destinationParentDisplayURL, let leaf = creation.destinationLeafName {
                retained.append(dir.appendingPathComponent(leaf, isDirectory: creation.kind == .folder))
            }
        case let .relocation(relocation):
            relativePaths = [relocation.sourceRelativePath, relocation.destinationRelativePath]
            if let dir = relocation.sourceParentDisplayURL, let leaf = relocation.sourceLeafName {
                retained.append(dir.appendingPathComponent(leaf))
            }
            if let dir = relocation.destinationParentDisplayURL, let leaf = relocation.destinationLeafName {
                retained.append(dir.appendingPathComponent(leaf))
            }
            if let item = relocation.relocatedItemDisplayURL { retained.append(item) }
        case let .trash(trash):
            relativePaths = [trash.sourceRelativePath]
            if let recoveryPath = trash.recoveryRelativePath { relativePaths.append(recoveryPath) }
            if case let .removalIndeterminate(path) = trash.cleanupState { relativePaths.append(path) }
            if let staged = trash.actualStagedEntryRecoveryRelativePath { relativePaths.append(staged) }
            if let dir = trash.sourceParentDisplayURL, let leaf = trash.sourceLeafName {
                retained.append(dir.appendingPathComponent(leaf))
            }
            if let item = trash.expectedItemDisplayURL { retained.append(item) }
            if let trashURL = trash.reportedTrashURL { retained.append(trashURL) }
        }
        return relativePaths.map { rootDisplayURL.appendingPathComponent($0, isDirectory: false) }
            + retained + textRecoveryRecords.map(\.originalURL)
    }

    func replacingPayload(
        _ payload: Payload,
        textRecoveryRecords: [WorkspaceMutationTextRecoveryRecord],
        updatedAt: Date = Date()
    ) -> Self {
        Self(
            id: id, updatedAt: updatedAt, rootBookmarkData: rootBookmarkData,
            rootDisplayURL: rootDisplayURL, rootExpectation: rootExpectation,
            payload: payload, textRecoveryRecords: textRecoveryRecords
        )
    }

    func replacingRootBookmark(
        _ rootBookmarkData: Data, rootDisplayURL: URL, updatedAt: Date = Date()
    ) -> Self {
        Self(
            id: id, updatedAt: updatedAt, rootBookmarkData: rootBookmarkData,
            rootDisplayURL: rootDisplayURL, rootExpectation: rootExpectation,
            payload: payload, textRecoveryRecords: textRecoveryRecords
        )
    }
}
