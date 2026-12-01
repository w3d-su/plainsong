import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func installWorkspaceCreationRecovery(
        _ indeterminate: WorkspaceIndeterminateItemCreation,
        kind: WorkspaceCreationKind,
        recoveryID: UUID = UUID()
    ) {
        let recovery: WorkspaceMutationRecoveryContext = .creation(.init(
            id: recoveryID,
            destination: indeterminate.destination,
            kind: kind,
            parentExpectation: nil,
            isPlanned: false,
            expectedCreatedItem: indeterminate.createdExpectation,
            reason: indeterminate.reason,
            recoveryState: indeterminate.recoveryState,
            recoveryExpectation: indeterminate.recoveryExpectation,
            publicationSource: indeterminate.publicationSource,
            actualPublishedExpectation: indeterminate.actualPublishedExpectation
        ))
        do {
            try persistAndInstallWorkspaceMutationRecovery(recovery)
        } catch {
            workspaceMutationRecoveries[recoveryID] = recovery
            present(error, title: "Could Not Preserve Workspace Recovery")
        }
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func prepareWorkspaceCreationRecoveryIntent(
        plan: WorkspaceItemCreationPlan,
        kind: WorkspaceCreationKind
    ) throws -> WorkspaceCreationRecoveryContext {
        guard let stagingLocation = plan.stagingLocation else {
            throw WorkspaceMutationOperationRecoveryError.invalidRecord(
                plan.destination.fileURL
            )
        }
        let destinationParentAuthority = try captureWorkspaceMutationParentAuthority(
            for: plan.destination, expecting: plan.parentExpectation
        )
        let context = WorkspaceCreationRecoveryContext(
            id: UUID(),
            destination: plan.destination,
            kind: kind,
            parentExpectation: plan.parentExpectation,
            destinationParentBookmarkData:
            destinationParentAuthority.bookmarkData,
            destinationParentDisplayURL: destinationParentAuthority.displayURL,
            destinationLeafName: destinationParentAuthority.location.relativePath,
            destinationParentAuthorityExpectation: plan.parentExpectation,
            destinationParentAuthorityLocation:
            destinationParentAuthority.location,
            publicationState: .planned,
            isPlanned: true,
            expectedCreatedItem: nil,
            reason: .namespaceChanged,
            recoveryState: .none,
            recoveryExpectation: nil,
            publicationSource: stagingLocation,
            actualPublishedExpectation: nil
        )
        try persistWorkspaceMutationRecoveryIntent(.creation(context))
        return context
    }

    func recordWorkspaceCreatedArtifact(
        _ artifact: WorkspacePreparedItemCreationArtifact,
        recoveryIntent: inout WorkspaceCreationRecoveryContext
    ) throws {
        var updated = recoveryIntent
        guard let publicationSource = updated.publicationSource,
              artifact.location == publicationSource
        else {
            throw WorkspaceMutationError.unexpectedDestination(
                artifact.location.fileURL
            )
        }
        let itemAuthority = try captureWorkspaceMutationItemBookmarkAuthority(
            at: artifact.location.fileURL,
            expecting: artifact.expectation
        )
        updated.expectedCreatedItem = artifact.expectation
        updated.recoveryState = .retained(artifact.location)
        updated.recoveryExpectation = artifact.expectation
        updated.publicationSource = artifact.location
        updated.createdItemBookmarkData = itemAuthority.bookmarkData
        updated.createdItemDisplayURL = itemAuthority.displayURL
        updated.createdItemAuthorityLocation = itemAuthority.location
        updated.publicationState = .prepared
        recoveryIntent = updated
        try persistWorkspaceMutationRecoveryIntent(.creation(updated))
    }

    func finishWorkspaceCreation(
        _ outcome: WorkspaceItemCreationOutcome,
        recoveryIntent: WorkspaceCreationRecoveryContext
    ) throws {
        switch outcome {
        case let .notCreated(failure):
            try finishWorkspaceCreationFailure(
                failure,
                recoveryIntent: recoveryIntent
            )
        case let .createdAndDurable(created):
            try finishDurableWorkspaceCreation(
                created,
                recoveryIntent: recoveryIntent
            )
        case let .creationStateIndeterminate(indeterminate):
            try finishIndeterminateWorkspaceCreation(
                indeterminate,
                recoveryIntent: recoveryIntent
            )
        }
    }

    private func finishWorkspaceCreationFailure(
        _ failure: WorkspaceItemMutationFailure,
        recoveryIntent: WorkspaceCreationRecoveryContext
    ) throws {
        var context = recoveryIntent
        context.isPlanned = false
        context.expectedCreatedItem = nil
        context.reason = failure
        context.recoveryState = .none
        context.recoveryExpectation = nil
        context.actualPublishedExpectation = nil
        try persistWorkspaceCreationOutcomeOrInstallRecovery(context)
        do {
            try releaseWorkspaceMutationRecovery(
                id: context.id,
                knownRecovery: .creation(context)
            )
        } catch {
            installWorkspaceCreationRecoveryContext(context)
            throw error
        }
        throw WorkspaceMutationError.operationFailed(
            failure,
            context.destination.fileURL
        )
    }

    private func finishDurableWorkspaceCreation(
        _ created: WorkspaceCreatedItem,
        recoveryIntent: WorkspaceCreationRecoveryContext
    ) throws {
        var context = recoveryIntent
        context.isPlanned = false
        context.expectedCreatedItem = created.expectation
        context.reason = .namespaceChanged
        context.recoveryState = .none
        context.recoveryExpectation = nil
        context.actualPublishedExpectation = nil
        do {
            context = try resolveWorkspaceCreationAuthorities(context)
            try requirePublishedWorkspaceCreation(context, expecting: created.expectation)
            context.publicationState = .committed
            try persistWorkspaceCreationOutcomeOrInstallRecovery(context)
            context = try resolveWorkspaceCreationAuthorities(context)
            guard context.publicationState == .committed else {
                throw WorkspaceMutationError.indeterminateOperation(
                    context.destination.fileURL,
                    .namespaceChanged
                )
            }
            try requirePublishedWorkspaceCreation(context, expecting: created.expectation)
            let preparedActivation = try prepareWorkspaceCreationActivationIfNeeded(
                context,
                expecting: created.expectation
            )
            context = try resolveWorkspaceCreationAuthorities(context)
            try requirePublishedWorkspaceCreation(context, expecting: created.expectation)
            if let preparedActivation {
                commitAnchoredFileSessionActivation(preparedActivation)
            }
            try releaseWorkspaceMutationRecovery(
                id: context.id,
                knownRecovery: .creation(context)
            )
        } catch {
            installWorkspaceCreationRecoveryContext(context)
            throw error
        }
    }

    private func finishIndeterminateWorkspaceCreation(
        _ indeterminate: WorkspaceIndeterminateItemCreation,
        recoveryIntent: WorkspaceCreationRecoveryContext
    ) throws {
        guard indeterminate.destination == recoveryIntent.destination else {
            throw WorkspaceMutationError.unexpectedDestination(
                indeterminate.destination.fileURL
            )
        }
        var context = recoveryIntent
        context.isPlanned = false
        context.expectedCreatedItem =
            indeterminate.createdExpectation ?? recoveryIntent.expectedCreatedItem
        context.reason = indeterminate.reason
        context.recoveryState = indeterminate.recoveryState
        context.recoveryExpectation =
            indeterminate.recoveryExpectation ?? recoveryIntent.recoveryExpectation
        context.publicationSource =
            indeterminate.publicationSource ?? recoveryIntent.publicationSource
        let reportedActualExpectation =
            indeterminate.actualPublishedExpectation ??
            recoveryIntent.actualPublishedExpectation
        context.actualPublishedExpectation =
            reportedActualExpectation == context.expectedCreatedItem
                ? nil
                : reportedActualExpectation
        captureMissingWorkspaceCreationAuthorityIfPossible(context: &context)
        do {
            try persistAndInstallWorkspaceMutationRecovery(.creation(context))
        } catch {
            installWorkspaceCreationRecoveryContext(context)
            throw error
        }
        refreshWorkspaceMutationReconciliationPrompt()
        throw WorkspaceMutationError.indeterminateOperation(
            indeterminate.destination.fileURL,
            indeterminate.reason
        )
    }

    func prepareWorkspaceCreationActivationIfNeeded(
        _ context: WorkspaceCreationRecoveryContext,
        expecting expectation: WorkspaceItemMutationExpectation
    ) throws -> PreparedAnchoredFileSessionActivation? {
        guard context.kind == .file,
              FileKind(url: context.destination.fileURL) != nil
        else {
            return nil
        }
        let preparedRead = try prepareEditorImageAssetDocumentRead(
            fileStore: fileStore,
            at: context.destination,
            expecting: expectation.identity
        )
        return try prepareAnchoredFileSessionActivation(
            file: preparedRead.result.file,
            at: context.destination,
            metadata: preparedRead.result.metadata,
            sha256Digest: preparedRead.result.sha256Digest,
            preparedImageAssetAuthority: preparedRead.preparedAuthority,
            excludingRecoveryID: context.id
        )
    }

    private func captureMissingWorkspaceCreationAuthorityIfPossible(
        context: inout WorkspaceCreationRecoveryContext
    ) {
        if let expectedCreatedItem = context.expectedCreatedItem,
           let publicationSource = context.publicationSource,
           context.createdItemBookmarkData == nil
        {
            do {
                let itemAuthority = try captureWorkspaceMutationItemBookmarkAuthority(
                    at: publicationSource.fileURL,
                    expecting: expectedCreatedItem
                )
                context.createdItemBookmarkData = itemAuthority.bookmarkData
                context.createdItemDisplayURL = itemAuthority.displayURL
                context.createdItemAuthorityLocation = itemAuthority.location
                context.publicationState = .prepared
            } catch {
                context.createdItemAuthorityLocation = nil
                context.publicationState = .unknown
            }
        } else if context.expectedCreatedItem != nil,
                  context.createdItemBookmarkData == nil
        {
            context.publicationState = .unknown
        }
    }

    private func persistWorkspaceCreationOutcomeOrInstallRecovery(
        _ context: WorkspaceCreationRecoveryContext
    ) throws {
        do {
            try persistWorkspaceMutationRecoveryIntent(.creation(context))
        } catch {
            installWorkspaceCreationRecoveryContext(context)
            throw error
        }
    }

    private func installWorkspaceCreationRecoveryContext(
        _ context: WorkspaceCreationRecoveryContext
    ) {
        workspaceMutationRecoveries[context.id] = .creation(context)
        refreshWorkspaceMutationReconciliationPrompt()
    }
}
