import Foundation
import WorkspaceKit

@MainActor
extension AppState {
    func reconcileWorkspaceCreation(
        _ installedContext: WorkspaceCreationRecoveryContext
    ) throws -> WorkspaceReconciliationResult {
        var context = try resolveWorkspaceCreationAuthorities(installedContext)
        switch context.publicationState {
        case .unknown:
            throw WorkspaceMutationError.indeterminateOperation(
                context.destination.fileURL,
                context.reason
            )

        case .planned:
            guard workspaceCreationPlannedIntentIsEmpty(context) else {
                throw WorkspaceMutationError.indeterminateOperation(
                    context.destination.fileURL,
                    context.reason
                )
            }
            try releaseWorkspaceMutationRecovery(
                id: context.id,
                knownRecovery: .creation(context)
            )
            refreshWorkspaceAfterFileSystemChange()
            return .creation

        case .prepared:
            guard let expectation = context.expectedCreatedItem,
                  workspaceCreationPreparedPublicationIsProven(
                      context,
                      expecting: expectation
                  )
            else {
                throw WorkspaceMutationError.indeterminateOperation(
                    context.destination.fileURL,
                    context.reason
                )
            }
            context.isPlanned = false
            context.recoveryState = .none
            context.recoveryExpectation = nil
            context.publicationState = .committed
            try persistWorkspaceMutationRecoveryUpdate(.creation(context))

        case .committed:
            break
        }

        return try reconcileCommittedWorkspaceCreation(context)
    }

    private func reconcileCommittedWorkspaceCreation(
        _ installedContext: WorkspaceCreationRecoveryContext
    ) throws -> WorkspaceReconciliationResult {
        var context = try resolveWorkspaceCreationAuthorities(installedContext)
        guard context.publicationState == .committed,
              let destinationExpectation = context.expectedCreatedItem
        else {
            throw WorkspaceMutationError.indeterminateOperation(
                context.destination.fileURL,
                context.reason
            )
        }
        try requirePublishedWorkspaceCreation(context, expecting: destinationExpectation)
        let preparedActivation: PreparedAnchoredFileSessionActivation?
        do {
            preparedActivation = try prepareWorkspaceCreationActivationIfNeeded(
                context,
                expecting: destinationExpectation
            )
        } catch {
            workspaceMutationRecoveries[context.id] = .creation(context)
            refreshWorkspaceMutationReconciliationPrompt()
            throw error
        }
        context = try resolveWorkspaceCreationAuthorities(context)
        try requirePublishedWorkspaceCreation(context, expecting: destinationExpectation)
        if let preparedActivation {
            commitAnchoredFileSessionActivation(preparedActivation)
        }
        try releaseWorkspaceMutationRecovery(
            id: context.id,
            knownRecovery: .creation(context)
        )
        refreshWorkspaceMutationReconciliationPrompt()
        refreshWorkspaceAfterFileSystemChange()
        return .creation
    }

    func requirePublishedWorkspaceCreation(
        _ context: WorkspaceCreationRecoveryContext,
        expecting expectation: WorkspaceItemMutationExpectation
    ) throws {
        guard workspaceCreationPublishedOutcomeIsProven(context, expecting: expectation) else {
            throw WorkspaceMutationError.indeterminateOperation(context.destination.fileURL, context.reason)
        }
    }

    func workspaceCreationPublishedOutcomeIsProven(
        _ context: WorkspaceCreationRecoveryContext,
        expecting expectation: WorkspaceItemMutationExpectation
    ) -> Bool {
        workspaceCreationPublishedOutcomeIsProvenImpl(
            context,
            expecting: expectation
        ) && workspaceCreationPublishedOutcomeIsProvenImpl(
            context,
            expecting: expectation
        )
    }

    private func workspaceCreationPublishedOutcomeIsProvenImpl(
        _ context: WorkspaceCreationRecoveryContext,
        expecting expectation: WorkspaceItemMutationExpectation
    ) -> Bool {
        guard context.expectedCreatedItem == expectation,
              context.actualPublishedExpectation == nil,
              context.publicationState == .prepared ||
              context.publicationState == .committed,
              context.recoveryState == .none,
              context.recoveryExpectation == nil
        else {
            return false
        }
        return workspaceCreationPublicationAuthorityIsProven(
            context,
            expecting: expectation
        )
    }

    private func workspaceCreationPublicationAuthorityIsProven(
        _ context: WorkspaceCreationRecoveryContext,
        expecting expectation: WorkspaceItemMutationExpectation
    ) -> Bool {
        guard
            let publicationSource = context.publicationSource,
            let parentExpectation = context.parentExpectation,
            context.destinationParentAuthorityExpectation == parentExpectation,
            !context.destinationParentAuthorityIsUnresolved,
            let destinationAuthority = context.destinationParentAuthorityLocation,
            !context.createdItemAuthorityIsUnresolved,
            let itemAuthority = context.createdItemAuthorityLocation,
            workspaceCreationItemKindIsSupported(context.kind, expectation: expectation),
            workspaceCreationEntryAddress(
                destinationAuthority,
                matches: context.destination,
                parentExpectation: parentExpectation
            ),
            workspaceCreationEntryAddress(
                itemAuthority,
                matches: context.destination,
                parentExpectation: parentExpectation
            ),
            workspaceMutationExactExpectationState(
                at: context.destination,
                expecting: expectation,
                parentExpectation: parentExpectation
            ) == .expected,
            workspaceMutationExactExpectationState(
                at: itemAuthority,
                expecting: expectation,
                parentExpectation: parentExpectation
            ) == .expected,
            workspaceMutationExactExpectationState(
                at: publicationSource,
                expecting: expectation,
                parentExpectation:
                publicationSource.rootAuthority.directoryMutationExpectation
            ) == .missing
        else {
            return false
        }
        return true
    }

    private func workspaceCreationEntryAddress(
        _ authority: WorkspaceFileSystemLocation,
        matches logicalLocation: WorkspaceFileSystemLocation,
        parentExpectation: WorkspaceItemMutationExpectation
    ) -> Bool {
        guard let authorityLeaf = exactRelativePathComponents(
                  authority.relativePath
              ).last,
              let logicalLeaf = exactRelativePathComponents(
                  logicalLocation.relativePath
              ).last,
              authorityLeaf.utf8.elementsEqual(logicalLeaf.utf8),
              (try? WorkspaceNoFollowItemInspector.inspectParent(of: authority)) ==
              parentExpectation,
              (try? WorkspaceNoFollowItemInspector.inspectParent(
                  of: logicalLocation
              )) == parentExpectation
        else {
            return false
        }
        return true
    }

    private func workspaceCreationItemKindIsSupported(
        _ kind: WorkspaceCreationKind,
        expectation: WorkspaceItemMutationExpectation
    ) -> Bool {
        switch kind {
        case .file:
            expectation.kind == .regularFile
        case .folder:
            expectation.kind == .directory
        }
    }

    func workspaceCreationPlannedIntentIsEmpty(
        _ context: WorkspaceCreationRecoveryContext
    ) -> Bool {
        workspaceCreationPlannedIntentIsEmptyImpl(context) &&
            workspaceCreationPlannedIntentIsEmptyImpl(context)
    }

    private func workspaceCreationPlannedIntentIsEmptyImpl(
        _ context: WorkspaceCreationRecoveryContext
    ) -> Bool {
        guard context.publicationState == .planned,
              context.expectedCreatedItem == nil,
              context.createdItemBookmarkData == nil,
              context.recoveryState == .none,
              context.recoveryExpectation == nil,
              context.actualPublishedExpectation == nil,
              let parentExpectation = context.parentExpectation,
              context.destinationParentAuthorityExpectation == parentExpectation,
              !context.destinationParentAuthorityIsUnresolved,
              let destinationAuthority = context.destinationParentAuthorityLocation,
              workspaceCreationEntryAddress(
                  destinationAuthority,
                  matches: context.destination,
                  parentExpectation: parentExpectation
              )
        else {
            return false
        }
        return [
            context.destination,
            context.publicationSource,
            context.recoveryState.location,
        ].compactMap { $0 }.allSatisfy(workspaceCreationCandidateIsMissing)
    }

    func workspaceCreationPreparedPublicationIsProven(
        _ context: WorkspaceCreationRecoveryContext,
        expecting expectation: WorkspaceItemMutationExpectation
    ) -> Bool {
        workspaceCreationPreparedPublicationIsProvenImpl(
            context,
            expecting: expectation
        ) && workspaceCreationPreparedPublicationIsProvenImpl(
            context,
            expecting: expectation
        )
    }

    private func workspaceCreationPreparedPublicationIsProvenImpl(
        _ context: WorkspaceCreationRecoveryContext,
        expecting expectation: WorkspaceItemMutationExpectation
    ) -> Bool {
        guard context.publicationState == .prepared,
              context.expectedCreatedItem == expectation,
              context.actualPublishedExpectation == nil
        else {
            return false
        }
        return workspaceCreationPublicationAuthorityIsProven(
            context,
            expecting: expectation
        )
    }

    func workspaceCreationCandidateIsMissing(
        _ location: WorkspaceFileSystemLocation
    ) -> Bool {
        do {
            _ = try WorkspaceNoFollowItemInspector.inspect(at: location)
            return false
        } catch WorkspaceAnchoredFileSystemError.missing {
            return true
        } catch {
            return false
        }
    }
}
