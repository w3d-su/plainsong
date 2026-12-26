import Foundation
import MarkdownCore
import WorkspaceKit

typealias FSLocation = WorkspaceFileSystemLocation
typealias FSRootAuthority = WorkspaceFileSystemRootAuthority
typealias ItemExp = WorkspaceItemMutationExpectation
typealias OpRecord = WorkspaceMutationOperationRecoveryRecord
typealias RecExp = WorkspaceMutationOperationRecoveryRecord.Expectation
typealias TextRecord = WorkspaceMutationTextRecoveryRecord
typealias MutErr = WorkspaceMutationError

enum WorkspaceMutationRecoveryOperation: Equatable { case creation, relocation, textRecovery, trash }
enum WorkspaceMutationRecoverySecondaryAction: Equatable { case keepEditorCopy, showEditorCopy, stopTracking }

struct WorkspaceMutationReconciliationPrompt: Equatable {
    let recoveryID: UUID, operation: WorkspaceMutationRecoveryOperation
    let sourceURL: URL, secondaryAction: WorkspaceMutationRecoverySecondaryAction
}

enum WorkspaceCreationPublicationState: Equatable {
    case unknown, planned, prepared, committed

    init(_ phase: OpRecord.CreationPublicationPhase?) {
        self = switch phase {
        case nil: .unknown
        case .planned?: .planned
        case .prepared?: .prepared
        case .committedCleanup?: .committed
        }
    }

    var recordPhase: OpRecord.CreationPublicationPhase? {
        switch self {
        case .unknown: nil
        case .planned: .planned
        case .prepared: .prepared
        case .committed: .committedCleanup
        }
    }
}

enum WorkspaceMutationSessionCommitState: Equatable {
    case unknown, pending, committed

    init(_ phase: OpRecord.SessionCommitPhase?) {
        self = switch phase {
        case nil: .unknown
        case .pendingSessionCommit?: .pending
        case .committedCleanup?: .committed
        }
    }

    var recordPhase: OpRecord.SessionCommitPhase? {
        switch self {
        case .unknown: nil
        case .pending: .pendingSessionCommit
        case .committed: .committedCleanup
        }
    }
}

typealias WorkspaceRelocationSessionCommitState = WorkspaceMutationSessionCommitState
typealias WorkspaceTrashSessionCommitState = WorkspaceMutationSessionCommitState

struct WorkspaceCreationRecoveryContext {
    let id: UUID, destination: FSLocation
    var data: OpRecord.Creation, locations: [AppState.RecoveryLocatorSlot: FSLocation] = [:]

    var rootAuthority: FSRootAuthority {
        destination.rootAuthority
    }

    var publicationState: WorkspaceCreationPublicationState {
        get { .init(data.publicationPhase) }
        set { data.publicationPhase = newValue.recordPhase }
    }

    var publicationSource: FSLocation? {
        data.publicationSourceRelativePath.flatMap { try? rootAuthority.location(relativePath: $0) }
    }

    var recoveryLocation: FSLocation? {
        switch data.recoveryState {
        case let .removalIndeterminate(path), let .retained(path): try? rootAuthority.location(relativePath: path)
        case .none, .unknown: nil
        }
    }

    var destParentUnresolved: Bool {
        data.destinationParentBookmarkData != nil && locations[.creationDestParent] == nil
    }

    var createdItemUnresolved: Bool {
        data.createdItemBookmarkData != nil && locations[.creationItem] == nil
    }
}

struct WorkspaceRelocationRecoveryContext {
    let id: UUID, source: FSLocation, destination: FSLocation
    var data: OpRecord.Relocation, locations: [AppState.RecoveryLocatorSlot: FSLocation] = [:]
    let records: [AppState.WorkspaceSessionRelocationRecord]
    var remainingSessionIDs: Set<ObjectIdentifier>

    var sessionCommitState: WorkspaceMutationSessionCommitState {
        get { .init(data.sessionCommitPhase) }
        set { data.sessionCommitPhase = newValue.recordPhase }
    }
}

struct WorkspaceTrashRecoveryContext {
    let id: UUID, source: FSLocation
    var data: OpRecord.Trash, locations: [AppState.RecoveryLocatorSlot: FSLocation] = [:]
    var records: [AppState.WorkspaceTrashSessionRecord], remainingSessionIDs: Set<ObjectIdentifier>

    var rootAuthority: FSRootAuthority {
        source.rootAuthority
    }

    var sessionCommitState: WorkspaceMutationSessionCommitState {
        get { .init(data.sessionCommitPhase) }
        set { data.sessionCommitPhase = newValue.recordPhase }
    }

    var recoveryLocation: FSLocation? {
        data.recoveryRelativePath.flatMap { try? rootAuthority.location(relativePath: $0) }
    }

    var stagingCleanupLocation: FSLocation? {
        guard case let .removalIndeterminate(path) = data.cleanupState else { return nil }
        return try? rootAuthority.location(relativePath: path)
    }

    var actualStagedEntryLocation: FSLocation? {
        data.actualStagedEntryRecoveryRelativePath.flatMap { try? rootAuthority.location(relativePath: $0) }
    }

    var expectedItemUnresolved: Bool {
        data.expectedItemBookmarkData != nil && locations[.trashItem] == nil
    }

    var reportedTrashUnresolved: Bool {
        data.reportedTrashBookmarkData != nil && locations[.reportedTrash] == nil
    }
}

struct UnavailableMutationRecovery { let record: OpRecord, failure: WorkspaceMutationOperationRecoveryError }

enum WorkspaceMutationRecoveryContext {
    case creation(WorkspaceCreationRecoveryContext), relocation(WorkspaceRelocationRecoveryContext)
    case trash(WorkspaceTrashRecoveryContext), unavailable(UnavailableMutationRecovery)

    var id: UUID {
        switch self {
        case let .creation(ctx): ctx.id
        case let .relocation(ctx): ctx.id
        case let .trash(ctx): ctx.id
        case let .unavailable(ctx): ctx.record.id
        }
    }

    var operation: WorkspaceMutationRecoveryOperation {
        switch self {
        case .creation: .creation
        case .relocation: .relocation
        case .trash: .trash
        case let .unavailable(ctx): ctx.record.operation
        }
    }

    var sourceURL: URL {
        switch self {
        case let .creation(ctx): ctx.destination.fileURL
        case let .relocation(ctx): ctx.source.fileURL
        case let .trash(ctx): ctx.source.fileURL
        case let .unavailable(ctx): ctx.record.sourceURL
        }
    }

    var remainingSessionIDs: Set<ObjectIdentifier> {
        switch self {
        case .creation, .unavailable: []
        case let .relocation(ctx): ctx.remainingSessionIDs
        case let .trash(ctx): ctx.remainingSessionIDs
        }
    }

    var remainingSessions: [DocumentSession] {
        switch self {
        case .creation, .unavailable: []
        case let .relocation(ctx):
            ctx.records.map(\.session).filter { ctx.remainingSessionIDs.contains(ObjectIdentifier($0)) }
        case let .trash(ctx):
            ctx.records.map(\.session).filter { ctx.remainingSessionIDs.contains(ObjectIdentifier($0)) }
        }
    }

    var retainedCandidateLocations: [FSLocation] {
        switch self {
        case let .creation(ctx):
            [ctx.destination] + [
                ctx.locations[.creationDestParent], ctx.recoveryLocation,
                ctx.publicationSource, ctx.locations[.creationItem],
            ].compactMap(\.self)
        case let .relocation(ctx):
            [ctx.source, ctx.destination] + [
                ctx.locations[.relocSrcParent], ctx.locations[.relocDstParent], ctx.locations[.relocItem],
            ].compactMap(\.self)
        case let .trash(ctx):
            [ctx.source] + [
                ctx.locations[.trashSrcParent], ctx.locations[.trashItem], ctx.recoveryLocation,
                ctx.locations[.reportedTrash], ctx.stagingCleanupLocation, ctx.actualStagedEntryLocation,
            ].compactMap(\.self)
        case .unavailable: []
        }
    }

    var recordPayload: OpRecord.Payload {
        switch self {
        case let .creation(ctx): .creation(ctx.data)
        case let .relocation(ctx): .relocation(ctx.data)
        case let .trash(ctx): .trash(ctx.data)
        case let .unavailable(ctx): ctx.record.payload
        }
    }
}

enum WorkspaceReconciliationResult {
    case creation, relocation([AppState.WorkspaceSessionRelocationRecord])
    case trashFinished([AppState.WorkspaceTrashSessionRecord]), trashRestored([AppState.WorkspaceTrashSessionRecord])
}

enum WorkspaceMutationError: LocalizedError {
    case invalidName, workspaceRootIsImmutable, operationAlreadyInProgress, imageInsertionInProgress
    case unavailableWorkspaceDirectory, itemOutsideWorkspace(URL), staleWorkspaceSnapshot(URL)
    case unprovenSessionAuthority(URL), indeterminateSession(URL), unsavedChanges(URL)
    case sessionDestinationConflict(URL), trashStagingCleanupRequired(URL), unexpectedDestination(URL)
    case operationFailed(WorkspaceItemMutationFailure, URL), indeterminateOperation(URL, WorkspaceItemMutationFailure)

    var errorDescription: String? {
        switch self {
        case .invalidName: "The item name must be one filename without path traversal."
        case .workspaceRootIsImmutable: "The workspace root cannot be renamed, moved, or trashed from the sidebar."
        case let .itemOutsideWorkspace(url): "\(url.lastPathComponent) is outside the active workspace."
        case let .staleWorkspaceSnapshot(url):
            "\(url.lastPathComponent) changed after the workspace snapshot. Refresh and try again."
        case let .unprovenSessionAuthority(url): "The editor can no longer prove ownership of \(url.lastPathComponent)."
        case let .indeterminateSession(url): "\(url.lastPathComponent) already requires filesystem reconciliation."
        case let .unsavedChanges(url): "Save or discard changes in \(url.lastPathComponent) before moving it to Trash."
        case let .sessionDestinationConflict(url):
            "An editor session or pending editor state already owns \(url.lastPathComponent)."
        case .operationAlreadyInProgress: "Another workspace filesystem operation is still in progress."
        case .imageInsertionInProgress:
            "Wait for the current image insertion to finish before moving workspace items."
        case .unavailableWorkspaceDirectory:
            "The selected workspace folder is no longer available. Refresh and try again."
        case let .trashStagingCleanupRequired(url):
            "Plainsong could not remove its hidden staging folder \(url.lastPathComponent) from the workspace."
        case let .unexpectedDestination(url): "The file operation completed at an unexpected location: \(url.path)."
        case let .operationFailed(failure, url): "Could not move \(url.lastPathComponent): \(failure)."
        case let .indeterminateOperation(url, failure):
            "The final location of \(url.lastPathComponent) could not be proven (\(failure))."
        }
    }
}
