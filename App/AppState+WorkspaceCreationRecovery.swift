import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor extension AppState {
    func performWorkspaceCreation(named name: String, kind: WorkspaceCreationKind, directoryID: WorkspaceFileNode.ID?) {
        presentError(title: "Workspace Operation Failed") {
            try validateWorkspaceMutationRecoveryStoresLoaded()
            guard registry.workspaceMutationNamespaceDepth == 0 else { throw MutErr.operationAlreadyInProgress }
            guard workspaceRootContext.workspaceImageAssetInsertionCount == 0
            else { throw MutErr.imageInsertionInProgress }
            guard let tree = workspaceTree, let rootAuth = workspaceRootContext.workspaceSearchRootAuthority,
                  workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration
            else { throw MutErr.unavailableWorkspaceDirectory }
            let dir: (relativePath: String, expectation: ItemExp) = try {
                guard let directoryID else { return ("", rootAuth.directoryMutationExpectation) }
                guard let node = tree.node(id: directoryID),
                      node.isDirectory else { throw MutErr.unavailableWorkspaceDirectory }
                if node.relativePath.isEmpty { return ("", rootAuth.directoryMutationExpectation) }
                guard let exp = node.mutationExpectation else { throw MutErr.unavailableWorkspaceDirectory }
                return (node.relativePath, exp)
            }()
            let ops = registry.fileOperations; let plan = kind == .file
                ? try ops.makeFileCreationPlan(named: name, inDirectoryRelativePath: dir.relativePath,
                                               rootAuthority: rootAuth, expectingDirectory: dir.expectation)
                : try ops.makeFolderCreationPlan(named: name, inDirectoryRelativePath: dir.relativePath,
                                                 rootAuthority: rootAuth, expectingDirectory: dir.expectation)
            try validateWorkspaceMutationDestinationOwnership(plan.destination)
            let (outcome, intent): (WorkspaceItemCreationOutcome, WorkspaceCreationRecoveryContext) =
                try withWorkspaceNamespaceMutation([]) {
                    var intent = try prepareWorkspaceCreationRecoveryIntent(plan: plan, kind: kind)
                    let rec: (WorkspacePreparedItemCreationArtifact) throws -> Void = {
                        try self.recordWorkspaceCreatedArtifact($0, recoveryIntent: &intent)
                    }
                    let outcome = kind == .file
                        ? ops.createFile(using: plan, recordingCreatedArtifact: rec)
                        : ops.createFolder(using: plan, recordingCreatedArtifact: rec)
                    return (outcome, intent)
                }
            try finishWorkspaceCreation(outcome, recoveryIntent: intent)
        }
    }

    func installWorkspaceCreationRecovery(
        _ ind: WorkspaceIndeterminateItemCreation, kind: WorkspaceCreationKind, recoveryID: UUID = UUID()
    ) {
        persistAndInstallOrRetainRecovery(.creation(.init(
            id: recoveryID, destination: ind.destination,
            data: .init(destinationRelativePath: ind.destination.relativePath,
                        kind: kind == .file ? .file : .folder, isPlanned: false,
                        expectedCreatedItem: ind.createdExpectation?.recordExpectation, reason: ind.reason,
                        recoveryState: creationRecordRecoveryState(ind.recoveryState),
                        recoveryExpectation: ind.recoveryExpectation?.recordExpectation,
                        publicationSourceRelativePath: ind.publicationSource?.relativePath,
                        actualPublishedExpectation: ind.actualPublishedExpectation?.recordExpectation)
        )), failureTitle: "Could Not Preserve Workspace Recovery")
        refreshWorkspaceMutationReconciliationPrompt()
    }

    func prepareWorkspaceCreationRecoveryIntent(
        plan: WorkspaceItemCreationPlan, kind: WorkspaceCreationKind
    ) throws -> WorkspaceCreationRecoveryContext {
        guard let staging = plan.stagingLocation else {
            throw WorkspaceMutationOperationRecoveryError.invalidRecord(plan.destination.fileURL)
        }
        let parent = try captureWorkspaceMutationParentAuthority(for: plan.destination,
                                                                 expecting: plan.parentExpectation)
        let exp = plan.parentExpectation.recordExpectation
        let ctx = WorkspaceCreationRecoveryContext(
            id: UUID(), destination: plan.destination,
            data: .init(
                destinationRelativePath: plan.destination.relativePath, kind: kind == .file ? .file : .folder,
                parentExpectation: exp, destinationParentBookmarkData: parent.bookmarkData,
                destinationParentDisplayURL: parent.displayURL, destinationLeafName: parent.location.relativePath,
                destinationParentAuthorityExpectation: exp, publicationPhase: .planned, isPlanned: true,
                expectedCreatedItem: nil, reason: .namespaceChanged, recoveryState: .none,
                recoveryExpectation: nil, publicationSourceRelativePath: staging.relativePath,
                actualPublishedExpectation: nil
            ),
            locations: [.creationDestParent: parent.location]
        )
        try persistWorkspaceMutationRecoveryIntent(.creation(ctx)); return ctx
    }

    func recordWorkspaceCreatedArtifact(
        _ artifact: WorkspacePreparedItemCreationArtifact, recoveryIntent: inout WorkspaceCreationRecoveryContext
    ) throws {
        var updated = recoveryIntent
        guard let source = updated.publicationSource, artifact.location == source else {
            throw MutErr.unexpectedDestination(artifact.location.fileURL)
        }
        let auth = try captureWorkspaceMutationItemBookmarkAuthority(at: artifact.location.fileURL,
                                                                     expecting: artifact.expectation)
        let exp = artifact.expectation.recordExpectation, rel = artifact.location.relativePath
        updated.data.expectedCreatedItem = exp; updated.data.recoveryState = .retained(relativePath: rel)
        updated.data.recoveryExpectation = exp; updated.data.publicationSourceRelativePath = rel
        updated.data.createdItemBookmarkData = auth.bookmarkData; updated.data.createdItemDisplayURL = auth.displayURL
        updated.locations[.creationItem] = auth.location; updated.data.publicationPhase = .prepared
        recoveryIntent = updated; try persistWorkspaceMutationRecoveryIntent(.creation(updated))
    }

    func finishWorkspaceCreation(
        _ outcome: WorkspaceItemCreationOutcome, recoveryIntent: WorkspaceCreationRecoveryContext
    ) throws {
        var ctx = recoveryIntent; ctx.data.isPlanned = false
        switch outcome {
        case let .notCreated(failure):
            ctx.data.expectedCreatedItem = nil; ctx.data.reason = failure; ctx.data.recoveryState = .none
            ctx.data.recoveryExpectation = nil; ctx.data.actualPublishedExpectation = nil
            do {
                try persistWorkspaceMutationRecoveryIntent(.creation(ctx))
                try releaseWorkspaceMutationRecovery(id: ctx.id, knownRecovery: .creation(ctx))
            } catch { installCreationRecoveryContext(ctx); throw error }
            throw MutErr.operationFailed(failure, ctx.destination.fileURL)
        case let .createdAndDurable(created):
            ctx.data.expectedCreatedItem = created.expectation.recordExpectation; ctx.data.reason = .namespaceChanged
            ctx.data.recoveryState = .none; ctx.data.recoveryExpectation = nil
            ctx.data.actualPublishedExpectation = nil
            do {
                ctx = try resolveWorkspaceCreationAuthorities(ctx)
                try requirePublishedCreation(ctx, expecting: created.expectation)
                ctx.data.publicationPhase = .committedCleanup
                try persistWorkspaceMutationRecoveryIntent(.creation(ctx))
                try commitVerifiedCreation(&ctx, expecting: created.expectation)
            } catch { installCreationRecoveryContext(ctx); throw error }
        case let .creationStateIndeterminate(ind): try finishIndeterminateCreation(ind, base: ctx)
        }
    }

    private func finishIndeterminateCreation(
        _ ind: WorkspaceIndeterminateItemCreation, base: WorkspaceCreationRecoveryContext
    ) throws {
        guard ind.destination == base.destination else { throw MutErr.unexpectedDestination(ind.destination.fileURL) }
        var ctx = base
        ctx.data.expectedCreatedItem = ind.createdExpectation?.recordExpectation ?? base.data.expectedCreatedItem
        ctx.data.reason = ind.reason; ctx.data.recoveryState = creationRecordRecoveryState(ind.recoveryState)
        ctx.data.recoveryExpectation = ind.recoveryExpectation?.recordExpectation ?? base.data.recoveryExpectation
        ctx.data.publicationSourceRelativePath = ind.publicationSource?.relativePath
            ?? base.data.publicationSourceRelativePath
        let actual = ind.actualPublishedExpectation?.recordExpectation ?? base.data.actualPublishedExpectation
        ctx.data.actualPublishedExpectation = actual == ctx.data.expectedCreatedItem ? nil : actual
        if let expected = ctx.data.expectedCreatedItem?.runtimeValue, let source = ctx.publicationSource,
           ctx.data.createdItemBookmarkData == nil
        {
            do {
                let auth = try captureWorkspaceMutationItemBookmarkAuthority(at: source.fileURL, expecting: expected)
                ctx.data.createdItemBookmarkData = auth.bookmarkData; ctx.data.createdItemDisplayURL = auth.displayURL
                ctx.locations[.creationItem] = auth.location; ctx.data.publicationPhase = .prepared
            } catch { ctx.locations[.creationItem] = nil; ctx.data.publicationPhase = nil }
        } else if ctx.data.expectedCreatedItem != nil, ctx.data.createdItemBookmarkData == nil {
            ctx.data.publicationPhase = nil
        }
        do { try persistWorkspaceMutationRecoveryUpdate(.creation(ctx)) } catch {
            installCreationRecoveryContext(ctx); throw error
        }
        refreshWorkspaceMutationReconciliationPrompt()
        throw MutErr.indeterminateOperation(ind.destination.fileURL, ind.reason)
    }

    func resolveWorkspaceCreationAuthorities(
        _ installedContext: WorkspaceCreationRecoveryContext
    ) throws -> WorkspaceCreationRecoveryContext {
        var ctx = installedContext
        if let restored = try restorePersistedOperationRecord(id: ctx.id),
           case let .creation(dur) = restored.record.payload
        {
            ctx.data.destinationParentBookmarkData = dur.destinationParentBookmarkData
            ctx.data.destinationParentDisplayURL = dur.destinationParentDisplayURL
            ctx.data.destinationLeafName = dur.destinationLeafName
            ctx.data.destinationParentAuthorityExpectation = dur.destinationLocatorParentExpectation
            ctx.data.publicationPhase = dur.publicationPhase
            ctx.data.createdItemBookmarkData = dur.createdItemBookmarkData
            ctx.data.createdItemDisplayURL = dur.createdItemDisplayURL; ctx.locations = restored.authorities.locations
        } else { ctx.locations.removeAll() }
        registry.workspaceMutationRecoveries[ctx.id] = .creation(ctx); return ctx
    }

    func reconcileWorkspaceCreation(
        _ installedContext: WorkspaceCreationRecoveryContext
    ) throws -> WorkspaceReconciliationResult {
        var ctx = try resolveWorkspaceCreationAuthorities(installedContext)
        switch ctx.data.publicationPhase {
        case nil: throw MutErr.indeterminateOperation(ctx.destination.fileURL, ctx.data.reason)
        case .planned?:
            guard isCreationPlannedEmpty(ctx) else {
                throw MutErr.indeterminateOperation(ctx.destination.fileURL, ctx.data.reason)
            }
            try releaseWorkspaceMutationRecovery(id: ctx.id, knownRecovery: .creation(ctx))
            refreshWorkspaceAfterFileSystemChange(); return .creation
        case .prepared?:
            guard let exp = ctx.data.expectedCreatedItem?.runtimeValue,
                  mutationProvenTwice({
                      ctx.data.publicationPhase == .prepared && ctx.data.expectedCreatedItem?.runtimeValue == exp
                          && ctx.data.actualPublishedExpectation == nil
                          && hasCreationPublicationAuthority(ctx, expecting: exp)
                  }) else { throw MutErr.indeterminateOperation(ctx.destination.fileURL, ctx.data.reason) }
            ctx.data.isPlanned = false; ctx.data.recoveryState = .none
            ctx.data.recoveryExpectation = nil; ctx.data.publicationPhase = .committedCleanup
            try persistWorkspaceMutationRecoveryUpdate(.creation(ctx))
        case .committedCleanup?: break
        }
        guard let exp = ctx.data.expectedCreatedItem?.runtimeValue else {
            throw MutErr.indeterminateOperation(ctx.destination.fileURL, ctx.data.reason)
        }
        do { try commitVerifiedCreation(&ctx, expecting: exp) } catch {
            installCreationRecoveryContext(ctx); throw error
        }
        refreshWorkspaceMutationReconciliationPrompt(); refreshWorkspaceAfterFileSystemChange(); return .creation
    }

    private func requirePublishedCreation(_ ctx: WorkspaceCreationRecoveryContext, expecting exp: ItemExp) throws {
        guard mutationProvenTwice({
            ctx.data.expectedCreatedItem?.runtimeValue == exp && ctx.data.actualPublishedExpectation == nil
                && (ctx.data.publicationPhase == .prepared || ctx.data.publicationPhase == .committedCleanup)
                && ctx.data.recoveryState == .none && ctx.data.recoveryExpectation == nil
                && hasCreationPublicationAuthority(ctx, expecting: exp)
        }) else { throw MutErr.indeterminateOperation(ctx.destination.fileURL, ctx.data.reason) }
    }

    private func isCreationPlannedEmpty(_ ctx: WorkspaceCreationRecoveryContext) -> Bool {
        mutationProvenTwice {
            guard ctx.data.publicationPhase == .planned, ctx.data.expectedCreatedItem == nil,
                  ctx.data.createdItemBookmarkData == nil, ctx.data.recoveryState == .none,
                  ctx.data.recoveryExpectation == nil, ctx.data.actualPublishedExpectation == nil,
                  let parentExp = ctx.data.parentExpectation?.runtimeValue,
                  ctx.data.destinationLocatorParentExpectation?.runtimeValue == parentExp,
                  let destAuth = ctx.locations[.creationDestParent],
                  creationEntryAddress(destAuth, matches: ctx.destination, parentExp: parentExp) else { return false }
            return [ctx.destination, ctx.publicationSource, ctx.recoveryLocation].compactMap(\.self).allSatisfy {
                do {
                    _ = try WorkspaceNoFollowItemInspector.inspect(at: $0); return false
                } catch WorkspaceAnchoredFileSystemError.missing { return true } catch { return false }
            }
        }
    }

    private func commitVerifiedCreation(_ ctx: inout WorkspaceCreationRecoveryContext, expecting exp: ItemExp) throws {
        ctx = try resolveWorkspaceCreationAuthorities(ctx)
        guard ctx.data.publicationPhase == .committedCleanup else {
            throw MutErr.indeterminateOperation(ctx.destination.fileURL, .namespaceChanged)
        }
        try requirePublishedCreation(ctx, expecting: exp); let prepared: PreparedAnchoredFileSessionActivation? =
            if ctx.data.kind == .file, FileKind(url: ctx.destination.fileURL) != nil {
                try {
                    let read = try prepareEditorImageAssetDocumentRead(
                        fileStore: registry.fileStore, at: ctx.destination, expecting: exp.identity
                    )
                    return try prepareAnchoredFileSessionActivation(
                        file: read.result.file, at: ctx.destination, metadata: read.result.metadata,
                        sha256Digest: read.result.sha256Digest, preparedImageAssetAuthority: read.preparedAuthority,
                        excludingRecoveryID: ctx.id
                    )
                }()
            } else { nil }
        ctx = try resolveWorkspaceCreationAuthorities(ctx); try requirePublishedCreation(ctx, expecting: exp)
        if let prepared { commitAnchoredFileSessionActivation(prepared) }
        try releaseWorkspaceMutationRecovery(id: ctx.id, knownRecovery: .creation(ctx))
    }

    private func hasCreationPublicationAuthority(
        _ ctx: WorkspaceCreationRecoveryContext, expecting exp: ItemExp
    ) -> Bool {
        guard let source = ctx.publicationSource, let parentExp = ctx.data.parentExpectation?.runtimeValue,
              ctx.data.destinationLocatorParentExpectation?.runtimeValue == parentExp,
              let destAuth = ctx.locations[.creationDestParent], let itemAuth = ctx.locations[.creationItem],
              ctx.data.kind == .file ? exp.kind == .regularFile : exp.kind == .directory,
              creationEntryAddress(destAuth, matches: ctx.destination, parentExp: parentExp),
              creationEntryAddress(itemAuth, matches: ctx.destination, parentExp: parentExp),
              mutationExpectationState(at: ctx.destination, expecting: exp, parent: parentExp) == .expected,
              mutationExpectationState(at: itemAuth, expecting: exp, parent: parentExp) == .expected,
              mutationExpectationState(at: source, expecting: exp,
                                       parent: source.rootAuthority.directoryMutationExpectation) == .missing
        else { return false }
        return true
    }

    private func creationEntryAddress(_ auth: FSLocation, matches logical: FSLocation, parentExp: ItemExp) -> Bool {
        mutationEntryAddressMatches(auth, logical)
            && (try? WorkspaceNoFollowItemInspector.inspectParent(of: auth)) == parentExp
    }

    private func creationRecordRecoveryState(
        _ state: WorkspaceItemCreationRecoveryState
    ) -> OpRecord.CreationRecoveryState {
        switch state {
        case .none: .none
        case let .removalIndeterminate(loc): .removalIndeterminate(relativePath: loc.relativePath)
        case let .retained(loc): .retained(relativePath: loc.relativePath)
        case .unknown: .unknown
        }
    }

    private func installCreationRecoveryContext(_ ctx: WorkspaceCreationRecoveryContext) {
        registry.workspaceMutationRecoveries[ctx.id] = .creation(ctx); refreshWorkspaceMutationReconciliationPrompt()
    }
}
