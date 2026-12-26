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
        if let existing = workspaceMutationOperationRecoveryRecords[recovery.id] {
            if textRecords.isEmpty, !existing.textRecoveryRecords.isEmpty {
                textRecords = existing.textRecoveryRecords
            }
            return existing.replacingPayload(
                payload,
                textRecoveryRecords: adjustedTextRecoveryRecords(textRecords, for: recovery)
            )
        }
        textRecords = adjustedTextRecoveryRecords(textRecords, for: recovery)
        let rootAuthority = try workspaceMutationRootAuthority(for: recovery)
        let bookmarkData = try SecurityScopedAccess.withAccess(to: rootAuthority.securityScopedURL) {
            try rootAuthority.securityScopedURL.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        }
        return WorkspaceMutationOperationRecoveryRecord(
            id: recovery.id,
            updatedAt: Date(),
            rootBookmarkData: bookmarkData,
            rootDisplayURL: rootAuthority.canonicalRootURL,
            rootExpectation: .init(rootAuthority.directoryMutationExpectation),
            payload: payload,
            textRecoveryRecords: textRecords
        )
    }

    func workspaceMutationRecoveryContext(
        from record: WorkspaceMutationOperationRecoveryRecord,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        restoredAuthorities: RestoredRecoveryAuthorities
    ) throws -> WorkspaceMutationRecoveryContext {
        switch record.payload {
        case let .creation(c):
            let pubState: WorkspaceCreationPublicationState = switch c.publicationPhase {
            case nil: .unknown
            case .planned?: .planned
            case .prepared?: .prepared
            case .committedCleanup?: .committed
            }
            let recState: WorkspaceItemCreationRecoveryState = switch c.recoveryState {
            case .none: .none
            case let .removalIndeterminate(p): try .removalIndeterminate(rootAuthority.location(relativePath: p))
            case let .retained(p): try .retained(rootAuthority.location(relativePath: p))
            case .unknown: .unknown
            }
            return try .creation(.init(
                id: record.id,
                destination: rootAuthority.location(relativePath: c.destinationRelativePath),
                kind: c.kind == .file ? .file : .folder,
                parentExpectation: c.parentExpectation?.runtimeValue,
                destinationParentBookmarkData: c.destinationParentBookmarkData,
                destinationParentDisplayURL: c.destinationParentDisplayURL,
                destinationLeafName: c.destinationLeafName,
                destinationParentAuthorityExpectation: c.destinationLocatorParentExpectation?.runtimeValue,
                destinationParentAuthorityLocation: restoredAuthorities.creationDestinationParentLocation,
                publicationState: pubState,
                isPlanned: c.isPlanned ?? false,
                expectedCreatedItem: c.expectedCreatedItem?.runtimeValue,
                reason: c.reason,
                recoveryState: recState,
                recoveryExpectation: c.recoveryExpectation?.runtimeValue,
                publicationSource: c.publicationSourceRelativePath.map { try rootAuthority.location(relativePath: $0) },
                createdItemBookmarkData: c.createdItemBookmarkData,
                createdItemDisplayURL: c.createdItemDisplayURL,
                createdItemAuthorityLocation: restoredAuthorities.creationCreatedItemLocation,
                actualPublishedExpectation: c.actualPublishedExpectation?.runtimeValue
            ))
        case let .relocation(r):
            let commitState: WorkspaceRelocationSessionCommitState = switch r.sessionCommitPhase {
            case nil: .unknown
            case .pendingSessionCommit?: .pending
            case .committedCleanup?: .committed
            }
            return try .relocation(.init(
                id: record.id,
                source: rootAuthority.location(relativePath: r.sourceRelativePath),
                destination: rootAuthority.location(relativePath: r.destinationRelativePath),
                expectation: r.expectation.runtimeValue,
                sourceParentExpectation: r.sourceParentExpectation.runtimeValue,
                destinationParentExpectation: r.destinationParentExpectation.runtimeValue,
                sourceParentBookmarkData: r.sourceParentBookmarkData,
                sourceParentDisplayURL: r.sourceParentDisplayURL,
                sourceLeafName: r.sourceLeafName,
                sourceParentAuthorityExpectation: r.sourceLocatorParentExpectation.runtimeValue,
                sourceParentAuthorityLocation: restoredAuthorities.sourceParentLocation,
                destinationParentBookmarkData: r.destinationParentBookmarkData,
                destinationParentDisplayURL: r.destinationParentDisplayURL,
                destinationLeafName: r.destinationLeafName,
                destinationParentAuthorityExpectation: r.destinationLocatorParentExpectation.runtimeValue,
                destinationParentAuthorityLocation: restoredAuthorities.destinationParentLocation,
                relocatedItemBookmarkData: r.relocatedItemBookmarkData,
                relocatedItemDisplayURL: r.relocatedItemDisplayURL,
                relocatedItemAuthorityLocation: restoredAuthorities.relocatedItemLocation,
                sessionCommitState: commitState,
                reason: r.reason,
                actualMovedExpectation: r.actualMovedExpectation?.runtimeValue,
                records: [],
                remainingSessionIDs: []
            ))
        case let .trash(t):
            let commitState: WorkspaceTrashSessionCommitState = switch t.sessionCommitPhase {
            case nil: .unknown
            case .pendingSessionCommit?: .pending
            case .committedCleanup?: .committed
            }
            let cleanupState: WorkspaceTrashStagingCleanupState = switch t.cleanupState {
            case .notCreated: .notCreated
            case let .removalIndeterminate(p): try .removalIndeterminate(rootAuthority.location(relativePath: p))
            case .removed: .removed
            }
            return try .trash(.init(
                id: record.id,
                source: rootAuthority.location(relativePath: t.sourceRelativePath),
                expectation: t.expectation.runtimeValue,
                sourceParentExpectation: t.sourceParentExpectation.runtimeValue,
                sourceParentBookmarkData: t.sourceParentBookmarkData,
                sourceParentDisplayURL: t.sourceParentDisplayURL,
                sourceLeafName: t.sourceLeafName,
                sourceParentAuthorityExpectation: t.sourceLocatorParentExpectation.runtimeValue,
                sourceParentAuthorityLocation: restoredAuthorities.trashSourceParentLocation,
                expectedItemBookmarkData: t.expectedItemBookmarkData,
                expectedItemDisplayURL: t.expectedItemDisplayURL,
                expectedItemAuthorityLocation: restoredAuthorities.trashExpectedItemLocation,
                sessionCommitState: commitState,
                reason: t.reason,
                recoveryLocation: t.recoveryRelativePath.map { try rootAuthority.location(relativePath: $0) },
                reportedTrashURL: restoredAuthorities.reportedTrashDisplayURL ?? t.reportedTrashURL,
                reportedTrashBookmarkData: t.reportedTrashBookmarkData,
                reportedTrashAuthorityLocation: restoredAuthorities.reportedTrashLocation,
                cleanupState: cleanupState,
                actualStagedExpectation: t.actualStagedExpectation?.runtimeValue,
                actualStagedEntryRecoveryLocation: t.actualStagedEntryRecoveryRelativePath.map {
                    try rootAuthority.location(relativePath: $0)
                },
                records: [],
                remainingSessionIDs: []
            ))
        }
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
        case let .creation(c): c.destination.rootAuthority
        case let .relocation(r): r.source.rootAuthority
        case let .trash(t): t.source.rootAuthority
        case let .unavailable(u):
            throw WorkspaceMutationOperationRecoveryError.rootBookmarkUnavailable(u.record.sourceURL)
        }
    }

    func workspaceMutationOperationRecoveryPayload(
        for recovery: WorkspaceMutationRecoveryContext
    ) -> WorkspaceMutationOperationRecoveryRecord.Payload {
        switch recovery {
        case let .creation(c):
            let phase: WorkspaceMutationOperationRecoveryRecord.CreationPublicationPhase? = switch c.publicationState {
            case .unknown: nil
            case .planned: .planned
            case .prepared: .prepared
            case .committed: .committedCleanup
            }
            let state: WorkspaceMutationOperationRecoveryRecord.CreationRecoveryState = switch c.recoveryState {
            case .none: .none
            case let .removalIndeterminate(l): .removalIndeterminate(relativePath: l.relativePath)
            case let .retained(l): .retained(relativePath: l.relativePath)
            case .unknown: .unknown
            }
            return .creation(.init(
                destinationRelativePath: c.destination.relativePath,
                kind: c.kind == .file ? .file : .folder,
                parentExpectation: c.parentExpectation.map(WorkspaceMutationOperationRecoveryRecord.Expectation.init),
                destinationParentBookmarkData: c.destinationParentBookmarkData,
                destinationParentDisplayURL: c.destinationParentDisplayURL,
                destinationLeafName: c.destinationLeafName,
                destinationParentAuthorityExpectation: c.destinationParentAuthorityExpectation.map(WorkspaceMutationOperationRecoveryRecord.Expectation.init),
                publicationPhase: phase,
                isPlanned: c.isPlanned,
                expectedCreatedItem: c.expectedCreatedItem.map(WorkspaceMutationOperationRecoveryRecord.Expectation.init),
                createdItemBookmarkData: c.createdItemBookmarkData,
                createdItemDisplayURL: c.createdItemDisplayURL,
                reason: c.reason,
                recoveryState: state,
                recoveryExpectation: c.recoveryExpectation.map(WorkspaceMutationOperationRecoveryRecord.Expectation.init),
                publicationSourceRelativePath: c.publicationSource?.relativePath,
                actualPublishedExpectation: c.actualPublishedExpectation.map(WorkspaceMutationOperationRecoveryRecord.Expectation.init)
            ))
        case let .relocation(r):
            let phase: WorkspaceMutationOperationRecoveryRecord.RelocationSessionCommitPhase? = switch r.sessionCommitState {
            case .unknown: nil
            case .pending: .pendingSessionCommit
            case .committed: .committedCleanup
            }
            return .relocation(.init(
                sourceRelativePath: r.source.relativePath,
                destinationRelativePath: r.destination.relativePath,
                expectation: .init(r.expectation),
                sourceParentExpectation: .init(r.sourceParentExpectation),
                destinationParentExpectation: .init(r.destinationParentExpectation),
                sourceParentBookmarkData: r.sourceParentBookmarkData,
                sourceParentDisplayURL: r.sourceParentDisplayURL,
                sourceLeafName: r.sourceLeafName,
                sourceParentAuthorityExpectation: .init(r.sourceParentAuthorityExpectation),
                destinationParentBookmarkData: r.destinationParentBookmarkData,
                destinationParentDisplayURL: r.destinationParentDisplayURL,
                destinationLeafName: r.destinationLeafName,
                destinationParentAuthorityExpectation: .init(r.destinationParentAuthorityExpectation),
                relocatedItemBookmarkData: r.relocatedItemBookmarkData,
                relocatedItemDisplayURL: r.relocatedItemDisplayURL,
                sessionCommitPhase: phase,
                reason: r.reason,
                actualMovedExpectation: r.actualMovedExpectation.map(WorkspaceMutationOperationRecoveryRecord.Expectation.init)
            ))
        case let .trash(t):
            let cleanup: WorkspaceMutationOperationRecoveryRecord.TrashCleanupState = switch t.cleanupState {
            case .notCreated: .notCreated
            case let .removalIndeterminate(l): .removalIndeterminate(relativePath: l.relativePath)
            case .removed: .removed
            }
            let phase: WorkspaceMutationOperationRecoveryRecord.TrashSessionCommitPhase? = switch t.sessionCommitState {
            case .unknown: nil
            case .pending: .pendingSessionCommit
            case .committed: .committedCleanup
            }
            return .trash(.init(
                sourceRelativePath: t.source.relativePath,
                expectation: .init(t.expectation),
                sourceParentExpectation: .init(t.sourceParentExpectation),
                sourceParentBookmarkData: t.sourceParentBookmarkData,
                sourceParentDisplayURL: t.sourceParentDisplayURL,
                sourceLeafName: t.sourceLeafName,
                sourceParentAuthorityExpectation: .init(t.sourceParentAuthorityExpectation),
                expectedItemBookmarkData: t.expectedItemBookmarkData,
                expectedItemDisplayURL: t.expectedItemDisplayURL,
                sessionCommitPhase: phase,
                reason: t.reason,
                recoveryRelativePath: t.recoveryLocation?.relativePath,
                reportedTrashURL: t.reportedTrashURL,
                reportedTrashBookmarkData: t.reportedTrashBookmarkData,
                cleanupState: cleanup,
                actualStagedExpectation: t.actualStagedExpectation.map(WorkspaceMutationOperationRecoveryRecord.Expectation.init),
                actualStagedEntryRecoveryRelativePath: t.actualStagedEntryRecoveryLocation?.relativePath
            ))
        case let .unavailable(u):
            return u.record.payload
        }
    }
}
