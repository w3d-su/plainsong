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
        var destinationParentBookmarkData: Data?
        var destinationParentDisplayURL: URL?
        var destinationLeafName: String?
        var destinationParentAuthorityExpectation: Expectation?
        var publicationPhase: CreationPublicationPhase?
        var isPlanned: Bool?
        let expectedCreatedItem: Expectation?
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
        var sourceParentBookmarkData: Data?
        var sourceParentDisplayURL: URL?
        var sourceLeafName: String?
        var sourceParentAuthorityExpectation: Expectation?
        var destinationParentBookmarkData: Data?
        var destinationParentDisplayURL: URL?
        var destinationLeafName: String?
        var destinationParentAuthorityExpectation: Expectation?
        var relocatedItemBookmarkData: Data?
        var relocatedItemDisplayURL: URL?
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
        var sourceParentBookmarkData: Data?
        var sourceParentDisplayURL: URL?
        var sourceLeafName: String?
        var sourceParentAuthorityExpectation: Expectation?
        var expectedItemBookmarkData: Data?
        var expectedItemDisplayURL: URL?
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
