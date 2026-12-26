import Foundation
import WorkspaceKit

@MainActor
extension AppState {
    func workspaceMutationOperationRecoveryRecord(
        for recovery: WorkspaceMutationRecoveryContext
    ) throws -> WorkspaceMutationOperationRecoveryRecord {
        if case let .unavailable(context) = recovery { return context.record }
        let payload = workspaceMutationOperationRecoveryPayload(for: recovery)
        var textRecords = recovery.remainingSessions.compactMap { workspaceMutationTextRecoveryRecord(for: $0) }
        if let existing = registry.workspaceMutationOperationRecoveryRecords[recovery.id] {
            if textRecords.isEmpty, !existing.textRecoveryRecords.isEmpty {
                textRecords = existing.textRecoveryRecords
            }
            return existing.replacingPayload(
                payload, textRecoveryRecords: adjustedTextRecoveryRecords(textRecords, for: recovery)
            )
        }
        textRecords = adjustedTextRecoveryRecords(textRecords, for: recovery)
        let rootAuthority = try workspaceMutationRootAuthority(for: recovery)
        let bookmarkData = try SecurityScopedAccess.withAccess(to: rootAuthority.securityScopedURL) {
            try rootAuthority.securityScopedURL.bookmarkData(
                options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil
            )
        }
        return WorkspaceMutationOperationRecoveryRecord(
            id: recovery.id, updatedAt: Date(), rootBookmarkData: bookmarkData,
            rootDisplayURL: rootAuthority.canonicalRootURL,
            rootExpectation: .init(rootAuthority.directoryMutationExpectation),
            payload: payload, textRecoveryRecords: textRecords
        )
    }

    func workspaceMutationRecoveryContext(
        from record: WorkspaceMutationOperationRecoveryRecord,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        restoredAuthorities: RestoredRecoveryAuthorities
    ) throws -> WorkspaceMutationRecoveryContext {
        switch record.payload {
        case let .creation(creation):
            try restoreCreationRecoveryContext(
                id: record.id, creation: creation, rootAuthority: rootAuthority,
                restoredAuthorities: restoredAuthorities
            )
        case let .relocation(relocation):
            try restoreRelocationRecoveryContext(
                id: record.id, relocation: relocation, rootAuthority: rootAuthority,
                restoredAuthorities: restoredAuthorities
            )
        case let .trash(trash):
            try restoreTrashRecoveryContext(
                id: record.id, trash: trash, rootAuthority: rootAuthority,
                restoredAuthorities: restoredAuthorities
            )
        }
    }

    private func restoreCreationRecoveryContext(
        id: UUID,
        creation: WorkspaceMutationOperationRecoveryRecord.Creation,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        restoredAuthorities: RestoredRecoveryAuthorities
    ) throws -> WorkspaceMutationRecoveryContext {
        let pubState: WorkspaceCreationPublicationState = switch creation.publicationPhase {
        case nil: .unknown
        case .planned?: .planned
        case .prepared?: .prepared
        case .committedCleanup?: .committed
        }
        let recState: WorkspaceItemCreationRecoveryState = switch creation.recoveryState {
        case .none: .none
        case let .removalIndeterminate(path): try .removalIndeterminate(rootAuthority.location(relativePath: path))
        case let .retained(path): try .retained(rootAuthority.location(relativePath: path))
        case .unknown: .unknown
        }
        return try .creation(.init(
            id: id, destination: rootAuthority.location(relativePath: creation.destinationRelativePath),
            kind: creation.kind == .file ? .file : .folder,
            parentExpectation: creation.parentExpectation?.runtimeValue,
            destinationParentBookmarkData: creation.destinationParentBookmarkData,
            destinationParentDisplayURL: creation.destinationParentDisplayURL,
            destinationLeafName: creation.destinationLeafName,
            destinationParentAuthorityExpectation: creation.destinationLocatorParentExpectation?.runtimeValue,
            destinationParentAuthorityLocation: restoredAuthorities.creationDestinationParentLocation,
            publicationState: pubState, isPlanned: creation.isPlanned ?? false,
            expectedCreatedItem: creation.expectedCreatedItem?.runtimeValue,
            reason: creation.reason, recoveryState: recState,
            recoveryExpectation: creation.recoveryExpectation?.runtimeValue,
            publicationSource: creation.publicationSourceRelativePath.map {
                try rootAuthority.location(relativePath: $0)
            },
            createdItemBookmarkData: creation.createdItemBookmarkData,
            createdItemDisplayURL: creation.createdItemDisplayURL,
            createdItemAuthorityLocation: restoredAuthorities.creationCreatedItemLocation,
            actualPublishedExpectation: creation.actualPublishedExpectation?.runtimeValue
        ))
    }

    private func restoreRelocationRecoveryContext(
        id: UUID,
        relocation: WorkspaceMutationOperationRecoveryRecord.Relocation,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        restoredAuthorities: RestoredRecoveryAuthorities
    ) throws -> WorkspaceMutationRecoveryContext {
        let commitState: WorkspaceRelocationSessionCommitState = switch relocation.sessionCommitPhase {
        case nil: .unknown
        case .pendingSessionCommit?: .pending
        case .committedCleanup?: .committed
        }
        return try .relocation(.init(
            id: id, source: rootAuthority.location(relativePath: relocation.sourceRelativePath),
            destination: rootAuthority.location(relativePath: relocation.destinationRelativePath),
            expectation: relocation.expectation.runtimeValue,
            sourceParentExpectation: relocation.sourceParentExpectation.runtimeValue,
            destinationParentExpectation: relocation.destinationParentExpectation.runtimeValue,
            sourceParentBookmarkData: relocation.sourceParentBookmarkData,
            sourceParentDisplayURL: relocation.sourceParentDisplayURL,
            sourceLeafName: relocation.sourceLeafName,
            sourceParentAuthorityExpectation: relocation.sourceLocatorParentExpectation.runtimeValue,
            sourceParentAuthorityLocation: restoredAuthorities.sourceParentLocation,
            destinationParentBookmarkData: relocation.destinationParentBookmarkData,
            destinationParentDisplayURL: relocation.destinationParentDisplayURL,
            destinationLeafName: relocation.destinationLeafName,
            destinationParentAuthorityExpectation: relocation.destinationLocatorParentExpectation.runtimeValue,
            destinationParentAuthorityLocation: restoredAuthorities.destinationParentLocation,
            relocatedItemBookmarkData: relocation.relocatedItemBookmarkData,
            relocatedItemDisplayURL: relocation.relocatedItemDisplayURL,
            relocatedItemAuthorityLocation: restoredAuthorities.relocatedItemLocation,
            sessionCommitState: commitState, reason: relocation.reason,
            actualMovedExpectation: relocation.actualMovedExpectation?.runtimeValue,
            records: [], remainingSessionIDs: []
        ))
    }

    private func restoreTrashRecoveryContext(
        id: UUID,
        trash: WorkspaceMutationOperationRecoveryRecord.Trash,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        restoredAuthorities: RestoredRecoveryAuthorities
    ) throws -> WorkspaceMutationRecoveryContext {
        let commitState: WorkspaceTrashSessionCommitState = switch trash.sessionCommitPhase {
        case nil: .unknown
        case .pendingSessionCommit?: .pending
        case .committedCleanup?: .committed
        }
        let cleanupState: WorkspaceTrashStagingCleanupState = switch trash.cleanupState {
        case .notCreated: .notCreated
        case let .removalIndeterminate(path): try .removalIndeterminate(rootAuthority.location(relativePath: path))
        case .removed: .removed
        }
        return try .trash(.init(
            id: id, source: rootAuthority.location(relativePath: trash.sourceRelativePath),
            expectation: trash.expectation.runtimeValue,
            sourceParentExpectation: trash.sourceParentExpectation.runtimeValue,
            sourceParentBookmarkData: trash.sourceParentBookmarkData,
            sourceParentDisplayURL: trash.sourceParentDisplayURL,
            sourceLeafName: trash.sourceLeafName,
            sourceParentAuthorityExpectation: trash.sourceLocatorParentExpectation.runtimeValue,
            sourceParentAuthorityLocation: restoredAuthorities.trashSourceParentLocation,
            expectedItemBookmarkData: trash.expectedItemBookmarkData,
            expectedItemDisplayURL: trash.expectedItemDisplayURL,
            expectedItemAuthorityLocation: restoredAuthorities.trashExpectedItemLocation,
            sessionCommitState: commitState, reason: trash.reason,
            recoveryLocation: trash.recoveryRelativePath.map { try rootAuthority.location(relativePath: $0) },
            reportedTrashURL: restoredAuthorities.reportedTrashDisplayURL ?? trash.reportedTrashURL,
            reportedTrashBookmarkData: trash.reportedTrashBookmarkData,
            reportedTrashAuthorityLocation: restoredAuthorities.reportedTrashLocation,
            cleanupState: cleanupState,
            actualStagedExpectation: trash.actualStagedExpectation?.runtimeValue,
            actualStagedEntryRecoveryLocation: trash.actualStagedEntryRecoveryRelativePath.map {
                try rootAuthority.location(relativePath: $0)
            },
            records: [], remainingSessionIDs: []
        ))
    }

    private func adjustedTextRecoveryRecords(
        _ records: [WorkspaceMutationTextRecoveryRecord],
        for recovery: WorkspaceMutationRecoveryContext
    ) -> [WorkspaceMutationTextRecoveryRecord] {
        guard case let .relocation(context) = recovery, context.sessionCommitState == .committed else {
            return records
        }
        let now = Date()
        return records.map { record in
            guard let relocation = context.records.first(where: {
                exactFileURLSpellingMatches($0.oldURL, record.originalURL)
            }) else { return record }
            return record.replacingOriginalURL(relocation.newURL, updatedAt: now)
        }
    }

    private func workspaceMutationRootAuthority(
        for recovery: WorkspaceMutationRecoveryContext
    ) throws -> WorkspaceFileSystemRootAuthority {
        switch recovery {
        case let .creation(creation): creation.destination.rootAuthority
        case let .relocation(relocation): relocation.source.rootAuthority
        case let .trash(trash): trash.source.rootAuthority
        case let .unavailable(unavailable):
            throw WorkspaceMutationOperationRecoveryError.rootBookmarkUnavailable(unavailable.record.sourceURL)
        }
    }

    func workspaceMutationOperationRecoveryPayload(
        for recovery: WorkspaceMutationRecoveryContext
    ) -> WorkspaceMutationOperationRecoveryRecord.Payload {
        switch recovery {
        case let .creation(creation): creationRecoveryPayload(creation)
        case let .relocation(relocation): relocationRecoveryPayload(relocation)
        case let .trash(trash): trashRecoveryPayload(trash)
        case let .unavailable(unavailable): unavailable.record.payload
        }
    }

    private func creationRecoveryPayload(
        _ creation: WorkspaceCreationRecoveryContext
    ) -> WorkspaceMutationOperationRecoveryRecord.Payload {
        let pubState = creation.publicationState
        let phase: WorkspaceMutationOperationRecoveryRecord.CreationPublicationPhase? = switch pubState {
        case .unknown: nil
        case .planned: .planned
        case .prepared: .prepared
        case .committed: .committedCleanup
        }
        let state: WorkspaceMutationOperationRecoveryRecord.CreationRecoveryState = switch creation.recoveryState {
        case .none: .none
        case let .removalIndeterminate(loc): .removalIndeterminate(relativePath: loc.relativePath)
        case let .retained(loc): .retained(relativePath: loc.relativePath)
        case .unknown: .unknown
        }
        return .creation(.init(
            destinationRelativePath: creation.destination.relativePath,
            kind: creation.kind == .file ? .file : .folder,
            parentExpectation: creation.parentExpectation
                .map(WorkspaceMutationOperationRecoveryRecord.Expectation.init),
            destinationParentBookmarkData: creation.destinationParentBookmarkData,
            destinationParentDisplayURL: creation.destinationParentDisplayURL,
            destinationLeafName: creation.destinationLeafName,
            destinationParentAuthorityExpectation: creation.destinationParentAuthorityExpectation
                .map(WorkspaceMutationOperationRecoveryRecord.Expectation.init),
            publicationPhase: phase, isPlanned: creation.isPlanned,
            expectedCreatedItem: creation.expectedCreatedItem
                .map(WorkspaceMutationOperationRecoveryRecord.Expectation.init),
            createdItemBookmarkData: creation.createdItemBookmarkData,
            createdItemDisplayURL: creation.createdItemDisplayURL,
            reason: creation.reason, recoveryState: state,
            recoveryExpectation: creation.recoveryExpectation
                .map(WorkspaceMutationOperationRecoveryRecord.Expectation.init),
            publicationSourceRelativePath: creation.publicationSource?.relativePath,
            actualPublishedExpectation: creation.actualPublishedExpectation
                .map(WorkspaceMutationOperationRecoveryRecord.Expectation.init)
        ))
    }

    private func relocationRecoveryPayload(
        _ relocation: WorkspaceRelocationRecoveryContext
    ) -> WorkspaceMutationOperationRecoveryRecord.Payload {
        let phase: WorkspaceMutationOperationRecoveryRecord.RelocationSessionCommitPhase? =
            switch relocation.sessionCommitState {
            case .unknown: nil
            case .pending: .pendingSessionCommit
            case .committed: .committedCleanup
            }
        return .relocation(.init(
            sourceRelativePath: relocation.source.relativePath,
            destinationRelativePath: relocation.destination.relativePath,
            expectation: .init(relocation.expectation),
            sourceParentExpectation: .init(relocation.sourceParentExpectation),
            destinationParentExpectation: .init(relocation.destinationParentExpectation),
            sourceParentBookmarkData: relocation.sourceParentBookmarkData,
            sourceParentDisplayURL: relocation.sourceParentDisplayURL,
            sourceLeafName: relocation.sourceLeafName,
            sourceParentAuthorityExpectation: .init(relocation.sourceParentAuthorityExpectation),
            destinationParentBookmarkData: relocation.destinationParentBookmarkData,
            destinationParentDisplayURL: relocation.destinationParentDisplayURL,
            destinationLeafName: relocation.destinationLeafName,
            destinationParentAuthorityExpectation: .init(relocation.destinationParentAuthorityExpectation),
            relocatedItemBookmarkData: relocation.relocatedItemBookmarkData,
            relocatedItemDisplayURL: relocation.relocatedItemDisplayURL,
            sessionCommitPhase: phase, reason: relocation.reason,
            actualMovedExpectation: relocation.actualMovedExpectation
                .map(WorkspaceMutationOperationRecoveryRecord.Expectation.init)
        ))
    }

    private func trashRecoveryPayload(
        _ trash: WorkspaceTrashRecoveryContext
    ) -> WorkspaceMutationOperationRecoveryRecord.Payload {
        let cleanup: WorkspaceMutationOperationRecoveryRecord.TrashCleanupState = switch trash.cleanupState {
        case .notCreated: .notCreated
        case let .removalIndeterminate(loc): .removalIndeterminate(relativePath: loc.relativePath)
        case .removed: .removed
        }
        let phase: WorkspaceMutationOperationRecoveryRecord.TrashSessionCommitPhase? = switch trash.sessionCommitState {
        case .unknown: nil
        case .pending: .pendingSessionCommit
        case .committed: .committedCleanup
        }
        return .trash(.init(
            sourceRelativePath: trash.source.relativePath,
            expectation: .init(trash.expectation),
            sourceParentExpectation: .init(trash.sourceParentExpectation),
            sourceParentBookmarkData: trash.sourceParentBookmarkData,
            sourceParentDisplayURL: trash.sourceParentDisplayURL,
            sourceLeafName: trash.sourceLeafName,
            sourceParentAuthorityExpectation: .init(trash.sourceParentAuthorityExpectation),
            expectedItemBookmarkData: trash.expectedItemBookmarkData,
            expectedItemDisplayURL: trash.expectedItemDisplayURL,
            sessionCommitPhase: phase, reason: trash.reason,
            recoveryRelativePath: trash.recoveryLocation?.relativePath,
            reportedTrashURL: trash.reportedTrashURL,
            reportedTrashBookmarkData: trash.reportedTrashBookmarkData,
            cleanupState: cleanup,
            actualStagedExpectation: trash.actualStagedExpectation
                .map(WorkspaceMutationOperationRecoveryRecord.Expectation.init),
            actualStagedEntryRecoveryRelativePath: trash.actualStagedEntryRecoveryLocation?.relativePath
        ))
    }
}
