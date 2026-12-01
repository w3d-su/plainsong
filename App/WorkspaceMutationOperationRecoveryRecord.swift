import Foundation
import WorkspaceKit

struct WorkspaceMutationOperationRecoveryRecord: Codable, Equatable, Identifiable {
    struct Expectation: Codable, Equatable {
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

    enum Payload: Codable, Equatable {
        case creation(Creation)
        case relocation(Relocation)
        case trash(Trash)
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
        case .creation:
            .creation
        case .relocation:
            .relocation
        case .trash:
            .trash
        }
    }

    var sourceURL: URL {
        let relativePath = switch payload {
        case let .creation(context):
            context.destinationRelativePath
        case let .relocation(context):
            context.sourceRelativePath
        case let .trash(context):
            context.sourceRelativePath
        }
        return rootDisplayURL.appendingPathComponent(relativePath, isDirectory: false)
    }

    /// Display-root candidates are only an App ownership reservation until the bookmark is
    /// restored. They are never filesystem authority, but they prevent a new mutation from
    /// claiming a path that an unloaded or unavailable recovery record still owns.
    var workspaceOwnedCandidateDisplayURLs: [URL] {
        var relativePaths: [String]
        var retainedDisplayURLs: [URL] = []
        switch payload {
        case let .creation(context):
            relativePaths = [context.destinationRelativePath]
            switch context.recoveryState {
            case .none, .unknown:
                break
            case let .removalIndeterminate(relativePath),
                 let .retained(relativePath):
                relativePaths.append(relativePath)
            }
            if let publicationSourceRelativePath = context.publicationSourceRelativePath {
                relativePaths.append(publicationSourceRelativePath)
            }
            if let createdItemDisplayURL = context.createdItemDisplayURL {
                retainedDisplayURLs.append(createdItemDisplayURL)
            }
            if let destinationParentDisplayURL = context.destinationParentDisplayURL,
               let destinationLeafName = context.destinationLeafName
            {
                retainedDisplayURLs.append(
                    destinationParentDisplayURL.appendingPathComponent(
                        destinationLeafName,
                        isDirectory: context.kind == .folder
                    )
                )
            }
        case let .relocation(context):
            relativePaths = [context.sourceRelativePath, context.destinationRelativePath]
            if let sourceParentDisplayURL = context.sourceParentDisplayURL,
               let sourceLeafName = context.sourceLeafName
            {
                retainedDisplayURLs.append(
                    sourceParentDisplayURL.appendingPathComponent(sourceLeafName)
                )
            }
            if let destinationParentDisplayURL = context.destinationParentDisplayURL,
               let destinationLeafName = context.destinationLeafName
            {
                retainedDisplayURLs.append(
                    destinationParentDisplayURL.appendingPathComponent(destinationLeafName)
                )
            }
            if let relocatedItemDisplayURL = context.relocatedItemDisplayURL {
                retainedDisplayURLs.append(relocatedItemDisplayURL)
            }
        case let .trash(context):
            relativePaths = [context.sourceRelativePath]
            if let recoveryRelativePath = context.recoveryRelativePath {
                relativePaths.append(recoveryRelativePath)
            }
            if case let .removalIndeterminate(relativePath) = context.cleanupState {
                relativePaths.append(relativePath)
            }
            if let recoveryRelativePath = context.actualStagedEntryRecoveryRelativePath {
                relativePaths.append(recoveryRelativePath)
            }
            if let sourceParentDisplayURL = context.sourceParentDisplayURL,
               let sourceLeafName = context.sourceLeafName
            {
                retainedDisplayURLs.append(
                    sourceParentDisplayURL.appendingPathComponent(sourceLeafName)
                )
            }
            if let expectedItemDisplayURL = context.expectedItemDisplayURL {
                retainedDisplayURLs.append(expectedItemDisplayURL)
            }
            if let reportedTrashURL = context.reportedTrashURL {
                retainedDisplayURLs.append(reportedTrashURL)
            }
        }
        return relativePaths.map {
            rootDisplayURL.appendingPathComponent($0, isDirectory: false)
        } + retainedDisplayURLs + textRecoveryRecords.map(\.originalURL)
    }

    func replacingPayload(
        _ payload: Payload,
        textRecoveryRecords: [WorkspaceMutationTextRecoveryRecord],
        updatedAt: Date = Date()
    ) -> WorkspaceMutationOperationRecoveryRecord {
        WorkspaceMutationOperationRecoveryRecord(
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
    ) -> WorkspaceMutationOperationRecoveryRecord {
        WorkspaceMutationOperationRecoveryRecord(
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
