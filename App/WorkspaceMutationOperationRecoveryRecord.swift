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
        let parentExpectation: Expectation?
        var destinationParentBookmarkData: Data?
        var destinationParentDisplayURL: URL?
        var destinationLeafName: String?
        var destinationParentAuthorityExpectation: Expectation?
        let publicationPhase: CreationPublicationPhase?
        let isPlanned: Bool?
        let expectedCreatedItem: Expectation?
        var createdItemBookmarkData: Data?
        var createdItemDisplayURL: URL?
        let reason: WorkspaceItemMutationFailure
        let recoveryState: CreationRecoveryState
        let recoveryExpectation: Expectation?
        let publicationSourceRelativePath: String?
        let actualPublishedExpectation: Expectation?

        init(
            destinationRelativePath: String,
            kind: CreationKind,
            parentExpectation: Expectation? = nil,
            destinationParentBookmarkData: Data? = nil,
            destinationParentDisplayURL: URL? = nil,
            destinationLeafName: String? = nil,
            destinationParentAuthorityExpectation: Expectation? = nil,
            publicationPhase: CreationPublicationPhase? = nil,
            isPlanned: Bool? = nil,
            expectedCreatedItem: Expectation?,
            createdItemBookmarkData: Data? = nil,
            createdItemDisplayURL: URL? = nil,
            reason: WorkspaceItemMutationFailure,
            recoveryState: CreationRecoveryState,
            recoveryExpectation: Expectation?,
            publicationSourceRelativePath: String?,
            actualPublishedExpectation: Expectation?
        ) {
            self.destinationRelativePath = destinationRelativePath
            self.kind = kind
            self.parentExpectation = parentExpectation
            self.destinationParentBookmarkData = destinationParentBookmarkData
            self.destinationParentDisplayURL = destinationParentDisplayURL
            self.destinationLeafName = destinationLeafName
            self.destinationParentAuthorityExpectation = destinationParentAuthorityExpectation
            self.publicationPhase = publicationPhase
            self.isPlanned = isPlanned
            self.expectedCreatedItem = expectedCreatedItem
            self.createdItemBookmarkData = createdItemBookmarkData
            self.createdItemDisplayURL = createdItemDisplayURL
            self.reason = reason
            self.recoveryState = recoveryState
            self.recoveryExpectation = recoveryExpectation
            self.publicationSourceRelativePath = publicationSourceRelativePath
            self.actualPublishedExpectation = actualPublishedExpectation
        }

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
        let sessionCommitPhase: RelocationSessionCommitPhase?
        let reason: WorkspaceItemMutationFailure
        let actualMovedExpectation: Expectation?

        init(
            sourceRelativePath: String,
            destinationRelativePath: String,
            expectation: Expectation,
            sourceParentExpectation: Expectation,
            destinationParentExpectation: Expectation,
            sourceParentBookmarkData: Data? = nil,
            sourceParentDisplayURL: URL? = nil,
            sourceLeafName: String? = nil,
            sourceParentAuthorityExpectation: Expectation? = nil,
            destinationParentBookmarkData: Data? = nil,
            destinationParentDisplayURL: URL? = nil,
            destinationLeafName: String? = nil,
            destinationParentAuthorityExpectation: Expectation? = nil,
            relocatedItemBookmarkData: Data? = nil,
            relocatedItemDisplayURL: URL? = nil,
            sessionCommitPhase: RelocationSessionCommitPhase? = nil,
            reason: WorkspaceItemMutationFailure,
            actualMovedExpectation: Expectation?
        ) {
            self.sourceRelativePath = sourceRelativePath
            self.destinationRelativePath = destinationRelativePath
            self.expectation = expectation
            self.sourceParentExpectation = sourceParentExpectation
            self.destinationParentExpectation = destinationParentExpectation
            self.sourceParentBookmarkData = sourceParentBookmarkData
            self.sourceParentDisplayURL = sourceParentDisplayURL
            self.sourceLeafName = sourceLeafName
            self.sourceParentAuthorityExpectation = sourceParentAuthorityExpectation
            self.destinationParentBookmarkData = destinationParentBookmarkData
            self.destinationParentDisplayURL = destinationParentDisplayURL
            self.destinationLeafName = destinationLeafName
            self.destinationParentAuthorityExpectation = destinationParentAuthorityExpectation
            self.relocatedItemBookmarkData = relocatedItemBookmarkData
            self.relocatedItemDisplayURL = relocatedItemDisplayURL
            self.sessionCommitPhase = sessionCommitPhase
            self.reason = reason
            self.actualMovedExpectation = actualMovedExpectation
        }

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
        let sessionCommitPhase: TrashSessionCommitPhase?
        let reason: WorkspaceItemMutationFailure
        let recoveryRelativePath: String?
        var reportedTrashURL: URL?
        var reportedTrashBookmarkData: Data?
        let cleanupState: TrashCleanupState
        let actualStagedExpectation: Expectation?
        let actualStagedEntryRecoveryRelativePath: String?

        init(
            sourceRelativePath: String,
            expectation: Expectation,
            sourceParentExpectation: Expectation,
            sourceParentBookmarkData: Data? = nil,
            sourceParentDisplayURL: URL? = nil,
            sourceLeafName: String? = nil,
            sourceParentAuthorityExpectation: Expectation? = nil,
            expectedItemBookmarkData: Data? = nil,
            expectedItemDisplayURL: URL? = nil,
            sessionCommitPhase: TrashSessionCommitPhase? = nil,
            reason: WorkspaceItemMutationFailure,
            recoveryRelativePath: String?,
            reportedTrashURL: URL?,
            reportedTrashBookmarkData: Data?,
            cleanupState: TrashCleanupState,
            actualStagedExpectation: Expectation?,
            actualStagedEntryRecoveryRelativePath: String?
        ) {
            self.sourceRelativePath = sourceRelativePath
            self.expectation = expectation
            self.sourceParentExpectation = sourceParentExpectation
            self.sourceParentBookmarkData = sourceParentBookmarkData
            self.sourceParentDisplayURL = sourceParentDisplayURL
            self.sourceLeafName = sourceLeafName
            self.sourceParentAuthorityExpectation = sourceParentAuthorityExpectation
            self.expectedItemBookmarkData = expectedItemBookmarkData
            self.expectedItemDisplayURL = expectedItemDisplayURL
            self.sessionCommitPhase = sessionCommitPhase
            self.reason = reason
            self.recoveryRelativePath = recoveryRelativePath
            self.reportedTrashURL = reportedTrashURL
            self.reportedTrashBookmarkData = reportedTrashBookmarkData
            self.cleanupState = cleanupState
            self.actualStagedExpectation = actualStagedExpectation
            self.actualStagedEntryRecoveryRelativePath = actualStagedEntryRecoveryRelativePath
        }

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
        let relativePath = switch payload {
        case let .creation(c): c.destinationRelativePath
        case let .relocation(r): r.sourceRelativePath
        case let .trash(t): t.sourceRelativePath
        }
        return rootDisplayURL.appendingPathComponent(relativePath, isDirectory: false)
    }

    var workspaceOwnedCandidateDisplayURLs: [URL] {
        var relativePaths: [String] = []
        var retained: [URL] = []
        switch payload {
        case let .creation(c):
            relativePaths = [c.destinationRelativePath]
            if case let .removalIndeterminate(p) = c.recoveryState { relativePaths.append(p) }
            if case let .retained(p) = c.recoveryState { relativePaths.append(p) }
            if let src = c.publicationSourceRelativePath { relativePaths.append(src) }
            if let item = c.createdItemDisplayURL { retained.append(item) }
            if let dir = c.destinationParentDisplayURL, let leaf = c.destinationLeafName {
                retained.append(dir.appendingPathComponent(leaf, isDirectory: c.kind == .folder))
            }
        case let .relocation(r):
            relativePaths = [r.sourceRelativePath, r.destinationRelativePath]
            if let dir = r.sourceParentDisplayURL, let leaf = r.sourceLeafName {
                retained.append(dir.appendingPathComponent(leaf))
            }
            if let dir = r.destinationParentDisplayURL, let leaf = r.destinationLeafName {
                retained.append(dir.appendingPathComponent(leaf))
            }
            if let item = r.relocatedItemDisplayURL { retained.append(item) }
        case let .trash(t):
            relativePaths = [t.sourceRelativePath]
            if let rec = t.recoveryRelativePath { relativePaths.append(rec) }
            if case let .removalIndeterminate(p) = t.cleanupState { relativePaths.append(p) }
            if let staged = t.actualStagedEntryRecoveryRelativePath { relativePaths.append(staged) }
            if let dir = t.sourceParentDisplayURL, let leaf = t.sourceLeafName {
                retained.append(dir.appendingPathComponent(leaf))
            }
            if let item = t.expectedItemDisplayURL { retained.append(item) }
            if let trashURL = t.reportedTrashURL { retained.append(trashURL) }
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
            id: id,
            updatedAt: updatedAt,
            rootBookmarkData: rootBookmarkData,
            rootDisplayURL: rootDisplayURL,
            rootExpectation: rootExpectation,
            payload: payload,
            textRecoveryRecords: textRecoveryRecords
        )
    }

    func replacingRootBookmark(
        _ rootBookmarkData: Data,
        rootDisplayURL: URL,
        updatedAt: Date = Date()
    ) -> Self {
        Self(
            id: id,
            updatedAt: updatedAt,
            rootBookmarkData: rootBookmarkData,
            rootDisplayURL: rootDisplayURL,
            rootExpectation: rootExpectation,
            payload: payload,
            textRecoveryRecords: textRecoveryRecords
        )
    }
}
