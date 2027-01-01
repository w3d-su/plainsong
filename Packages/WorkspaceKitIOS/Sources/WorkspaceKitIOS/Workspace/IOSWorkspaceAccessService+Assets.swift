import Foundation
import WorkspaceCore

extension IOSWorkspaceAccessService: IOSWorkspaceAssetWriting {
    public nonisolated func stage(
        _ request: IOSImageAssetRequest, grant: IOSWorkspaceGrant
    ) async throws -> IOSStagedImageAsset {
        try Task.checkCancellation()
        guard grant.scope == .directory else { throw IOSAssetStageFailure.failed(.requiresDirectoryGrant) }
        guard IOSWorkspacePathAuthority.isValidImageContentType(request.contentType) else {
            throw IOSAssetStageFailure.failed(.unsupportedType)
        }
        let lease: IOSRetainedAccessLease = try await MainActor.run {
            let acquired = try acquireLease(for: grant)
            guard let retained = acquired as? IOSRetainedAccessLease else {
                acquired.release()
                throw IOSAssetStageFailure.failed(.permissionDenied)
            }
            return retained
        }
        let token = UUID()
        do {
            let asset = try await writeAsset(request, grant: grant, lease: lease, ownershipToken: token)
            await MainActor.run { lease.release() }
            return asset
        } catch let handoff as IOSStageLeaseHandoff {
            throw handoff.failure
        } catch is CancellationError {
            let retained = await Task { await self.cleanupCancelledStage(request, token: token, grant: grant) }.value
            await MainActor.run { lease.release() }
            if let retained { throw IOSAssetStageFailure.retained(retained) }
            throw CancellationError()
        } catch {
            await MainActor.run { lease.release() }
            if let failure = error as? IOSAssetStageFailure { throw failure }
            throw IOSAssetStageFailure.failed(IOSWorkspaceFailureMapping.map(error))
        }
    }

    public nonisolated func validate(_ asset: IOSStagedImageAsset) async throws {
        try Task.checkCancellation()
        let owned = try await MainActor.run { () throws -> IOSOwnedAssetRecord in
            guard let rec = ownedAssets[asset.ownershipToken], rec.operationID == asset.operationID,
                  rec.rootRelative == asset.targetLocation.relativePath
            else { throw IOSWorkspaceFailure.indeterminate }
            guard !rec.removed else { throw IOSWorkspaceFailure.notFound }
            return rec
        }
        let ticket = await MainActor.run { retainOperation(workspaceID: asset.targetLocation.workspaceID) }
        let item: IOSWorkspaceFileItem
        do {
            item = try await boundedMetadata(
                url: asset.targetLocation.fileURL, relativePath: asset.targetLocation.relativePath, root: owned.rootURL
            ) { _ in if let ticket { await MainActor.run { self.finish(ticket) } } }
            if let ticket { await MainActor.run { finish(ticket) } }
        } catch let draining as IOSDrainingCoordinationFailure {
            try throwDraining(draining)
        } catch {
            if let ticket { await MainActor.run { finish(ticket) } }
            throw error
        }
        try Self.verifyAssetItem(item, expectedID: asset.ownedFileIdentity.rawValue, expectedSize: owned.byteCount)
    }

    public nonisolated func commit(_ asset: IOSStagedImageAsset) async -> IOSAssetCommitOutcome {
        await MainActor.run {
            guard var owned = ownedAssets[asset.ownershipToken], owned.operationID == asset.operationID else {
                return .retained(receipt(asset, reason: .indeterminate))
            }
            if owned.removed { return .retained(receipt(asset, reason: .notFound)) }
            owned.committed = true
            ownedAssets[asset.ownershipToken] = owned
            recordSettledAsset(asset.ownershipToken)
            return .committed
        }
    }

    public nonisolated func rollback(_ asset: IOSStagedImageAsset) async -> IOSAssetRollbackOutcome {
        if Task.isCancelled { return await Task { await self.performRollback(asset) }.value }
        return await performRollback(asset)
    }

    nonisolated func performRollback(_ asset: IOSStagedImageAsset) async -> IOSAssetRollbackOutcome {
        let decision: (owned: IOSOwnedAssetRecord?, removed: Bool) = await MainActor.run {
            guard let owned = ownedAssets[asset.ownershipToken], owned.operationID == asset.operationID,
                  !owned.committed, owned.rootRelative == asset.targetLocation.relativePath
            else { return (nil, false) }
            return (owned, owned.removed)
        }
        if decision.removed { return .removed }
        guard let owned = decision.owned, let identity = owned.providerIdentity else {
            return .retained(receipt(asset, reason: .indeterminate))
        }
        return await removeOwnedLeaf(asset: asset, owned: owned, identity: identity)
    }
}

private enum IOSRemoveResult: Sendable {
    case removed
    case drained(IOSWorkspaceFailure)
    case failed(IOSWorkspaceFailure)
}

extension IOSWorkspaceAccessService {
    func ownedCreateFile(
        context: IOSDetachedAdmission, location: IOSFileLocation, data: Data, operationID: UUID
    ) async throws -> IOSWorkspaceFileItem {
        try await IOSCoordinatedIOExecutor.raceDrained(
            timeoutNanoseconds: context.timeoutNanoseconds,
            onDrain: {
                await self.settleLateCreate(
                    $0, context: context, location: location, byteCount: data.count, operationID: operationID
                )
            },
            body: {
                try await context.files.createFile(
                    url: location.fileURL, relativePath: location.relativePath, data: data, root: context.rootURL
                )
            }
        )
    }

    nonisolated func unpublishedLeaf(
        _ leaf: IOSPersistedLeaf, context: IOSDetachedAdmission, operationID: UUID, reason: IOSWorkspaceFailure
    ) -> IOSUnpublishedLeaf {
        IOSUnpublishedLeaf(
            operationID: operationID, workspaceID: context.ticket.workspaceID,
            generation: context.ticket.generation, leaf: leaf, reason: reason
        )
    }

    func throwUnpublishedOrClean(
        _ leaf: IOSPersistedLeaf, context: IOSDetachedAdmission, operationID: UUID, reason: IOSWorkspaceFailure
    ) async throws -> Never {
        let outcome: IOSRemoveResult = if let identity = leaf.providerIdentity {
            await raceRemoveOwned(
                url: leaf.url, relativePath: leaf.relativePath, root: leaf.root, identity: identity
            ) { _ in
                await MainActor.run {
                    self.persistedLeaves[context.ticket.operationID] = nil
                    self.finish(context.ticket)
                }
            }
        } else {
            .failed(.indeterminate)
        }
        if case .drained = outcome {} else {
            persistedLeaves[operationID] = nil
            finish(context.ticket)
        }
        if case .removed = outcome { throw reason }
        throw unpublishedLeaf(leaf, context: context, operationID: operationID, reason: reason)
    }

    private func raceRemoveOwned(
        url: URL, relativePath: String, root: URL, identity: Data,
        onDrain: @escaping @Sendable (Result<Void, Error>) async -> Void
    ) async -> IOSRemoveResult {
        let (timeout, files) = (ports.coordinationTimeoutNanoseconds, ports.files)
        do {
            try await IOSCoordinatedIOExecutor.raceDrained(
                timeoutNanoseconds: timeout, onDrain: onDrain,
                body: {
                    try await files.removeIfOwned(
                        url: url, relativePath: relativePath, root: root, providerIdentity: identity
                    )
                }
            )
            return .removed
        } catch let failure as IOSWorkspaceFailure where failure == .notFound {
            return .removed
        } catch let draining as IOSDrainingCoordinationFailure {
            return .drained(draining.isCancellation ? .unavailable : .coordinationFailed)
        } catch {
            return .failed(IOSWorkspaceFailureMapping.map(error))
        }
    }

    /// The caller already holds a receipt. This waits for the create, then for a proved remove.
    /// It does not use another deadline race: that race would treat this cancelled drain as finished.
    private func settleLateCreate(
        _ result: Result<IOSWorkspaceFileItem, Error>,
        context: IOSDetachedAdmission, location: IOSFileLocation, byteCount: Int, operationID: UUID
    ) async {
        let leaf: IOSPersistedLeaf
        switch result {
        case let .success(item):
            leaf = IOSPersistedLeaf(
                url: item.url, relativePath: location.relativePath,
                byteCount: byteCount, providerIdentity: item.providerIdentity, root: context.rootURL
            )
        case let .failure(error as IOSFilePersistedButUnreadable):
            var recovered = error.leaf
            recovered.root = context.rootURL
            leaf = recovered
        default:
            finish(context.ticket)
            return
        }
        persistedLeaves[operationID] = leaf
        if let identity = leaf.providerIdentity {
            try? await context.files.removeIfOwned(
                url: leaf.url, relativePath: leaf.relativePath, root: leaf.root, providerIdentity: identity
            )
        }
        persistedLeaves[operationID] = nil
        finish(context.ticket)
    }

    private nonisolated func writeAsset(
        _ request: IOSImageAssetRequest, grant: IOSWorkspaceGrant,
        lease: IOSRetainedAccessLease, ownershipToken: UUID
    ) async throws -> IOSStagedImageAsset {
        guard request.destination.workspaceID == grant.workspaceID,
              request.destination.accessGeneration == grant.accessGeneration
        else { throw IOSAssetStageFailure.failed(.grantChanged) }
        let written = try await createUniquedAssetLeaf(request, grant: grant, lease: lease)
        let asset = IOSStagedImageAsset(
            operationID: request.operationID, targetLocation: written.leaf.location,
            relativePath: written.markdownRelative, ownedFileIdentity: written.leaf.resourceID,
            ownershipToken: ownershipToken
        )
        await MainActor.run {
            ownedAssets[ownershipToken] = IOSOwnedAssetRecord(
                operationID: request.operationID, ownershipToken: ownershipToken,
                rootRelative: written.leaf.location.relativePath, url: written.leaf.location.fileURL,
                rootURL: grant.rootURL, providerIdentity: written.leaf.location.resourceID?.rawValue,
                byteCount: request.bytes.count
            )
        }
        return try await verifyStagedAsset(asset, request: request, grant: grant, lease: lease)
    }

    private nonisolated func verifyStagedAsset(
        _ asset: IOSStagedImageAsset, request: IOSImageAssetRequest,
        grant: IOSWorkspaceGrant, lease: IOSRetainedAccessLease
    ) async throws -> IOSStagedImageAsset {
        do {
            try Task.checkCancellation()
            let item: IOSWorkspaceFileItem
            do {
                item = try await boundedMetadata(
                    url: asset.targetLocation.fileURL, relativePath: asset.targetLocation.relativePath,
                    root: grant.rootURL
                ) { _ in
                    _ = await self.performRollback(asset)
                    await MainActor.run { lease.release() }
                }
            } catch let draining as IOSDrainingCoordinationFailure {
                let reason: IOSWorkspaceFailure = draining.isCancellation ? .unavailable : .coordinationFailed
                throw IOSStageLeaseHandoff(failure: .retained(receipt(asset, reason: reason)))
            }
            try Self.verifyAssetItem(
                item, expectedID: asset.ownedFileIdentity.rawValue, expectedSize: request.bytes.count
            )
            try await MainActor.run {
                guard authorizes(workspaceID: grant.workspaceID, generation: grant.accessGeneration) else {
                    throw IOSWorkspaceFailure.grantChanged
                }
                if let confirmedID = item.providerIdentity {
                    ownedAssets[asset.ownershipToken]?.providerIdentity = confirmedID
                }
            }
            return asset
        } catch let handoff as IOSStageLeaseHandoff {
            throw handoff
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            switch await rollback(asset) {
            case .removed: throw IOSAssetStageFailure.failed(IOSWorkspaceFailureMapping.map(error))
            case let .retained(rec): throw IOSAssetStageFailure.retained(rec)
            }
        }
    }

    private nonisolated func createUniquedAssetLeaf(
        _ request: IOSImageAssetRequest, grant: IOSWorkspaceGrant, lease: IOSRetainedAccessLease
    ) async throws -> (leaf: IOSCreatedLeaf, markdownRelative: String) {
        let folder = await MainActor.run { assetDirectoryName }
        guard let paths = IOSWorkspacePathAuthority.uniquedAssetPaths(
            documentRelativePath: request.destination.relativePath, preferredFilename: request.preferredFilename,
            operationID: request.operationID, exists: { _ in false }, assetFolder: folder
        ) else { throw IOSAssetStageFailure.failed(.invalidPath) }
        do {
            return try await (createLeaf(request, grant: grant, lease: lease, rootRelative: paths.rootRelative),
                              paths.markdownRelative)
        } catch let failure as IOSWorkspaceFailure where failure == .alreadyExists {
            guard let retry = IOSWorkspacePathAuthority.uniquedAssetPaths(
                documentRelativePath: request.destination.relativePath, preferredFilename: request.preferredFilename,
                operationID: request.operationID, exists: { $0 == paths.rootRelative }, assetFolder: folder
            ), retry.rootRelative != paths.rootRelative
            else { throw IOSAssetStageFailure.failed(.alreadyExists) }
            return try await (createLeaf(request, grant: grant, lease: lease, rootRelative: retry.rootRelative),
                              retry.markdownRelative)
        } catch let unpublished as IOSUnpublishedLeaf {
            let loc = IOSFileLocation(
                workspaceID: unpublished.workspaceID, accessGeneration: unpublished.generation,
                relativePath: unpublished.leaf.relativePath, fileURL: unpublished.leaf.url,
                resourceID: unpublished.leaf.providerIdentity.map { IOSWorkspaceResourceIdentity(rawValue: $0) }
            )
            throw IOSAssetStageFailure.retained(IOSAssetRecoveryReceipt(
                operationID: unpublished.operationID, targetLocation: loc,
                ownershipToken: UUID(), reason: unpublished.reason
            ))
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as IOSAssetStageFailure {
            throw failure
        } catch {
            throw IOSAssetStageFailure.failed(IOSWorkspaceFailureMapping.map(error))
        }
    }

    private nonisolated func createLeaf(
        _ request: IOSImageAssetRequest, grant: IOSWorkspaceGrant, lease: IOSRetainedAccessLease, rootRelative: String
    ) async throws -> IOSCreatedLeaf {
        let url = await MainActor.run {
            records[grant.workspaceID].map { self.fileURL(record: $0, relativePath: rootRelative) } ?? grant.rootURL
        }
        let loc = IOSFileLocation(
            workspaceID: grant.workspaceID, accessGeneration: grant.accessGeneration,
            relativePath: rootRelative, fileURL: url, resourceID: nil
        )
        return try await createNewLeaf(at: loc, data: request.bytes, lease: lease, operationID: request.operationID)
    }

    private func removeOwnedLeaf(
        asset: IOSStagedImageAsset, owned: IOSOwnedAssetRecord, identity: Data
    ) async -> IOSAssetRollbackOutcome {
        let ticket = retainOperation(workspaceID: asset.targetLocation.workspaceID)
        let outcome = await raceRemoveOwned(
            url: owned.url, relativePath: owned.rootRelative, root: owned.rootURL, identity: identity
        ) { [token = asset.ownershipToken] result in
            let removed = Self.isRemovalOutcomeSuccess(result)
            await MainActor.run {
                if removed { self.recordSettledAsset(token, removed: true) }
                if let ticket { self.finish(ticket) }
            }
        }
        switch outcome {
        case .removed:
            recordSettledAsset(asset.ownershipToken, removed: true)
            if let ticket { finish(ticket) }
            return .removed
        case let .drained(reason): return .retained(receipt(asset, reason: reason))
        case let .failed(reason):
            if let ticket { finish(ticket) }
            return .retained(receipt(asset, reason: reason))
        }
    }

    private nonisolated func cleanupCancelledStage(
        _ request: IOSImageAssetRequest, token: UUID, grant: IOSWorkspaceGrant
    ) async -> IOSAssetRecoveryReceipt? {
        guard let owned = await MainActor.run(body: { ownedAssets[token] }) else { return nil }
        let loc = IOSFileLocation(
            workspaceID: grant.workspaceID, accessGeneration: grant.accessGeneration,
            relativePath: owned.rootRelative, fileURL: owned.url,
            resourceID: owned.providerIdentity.map { IOSWorkspaceResourceIdentity(rawValue: $0) }
        )
        let asset = IOSStagedImageAsset(
            operationID: request.operationID, targetLocation: loc, relativePath: owned.rootRelative,
            ownedFileIdentity: IOSWorkspaceResourceIdentity(rawValue: owned.providerIdentity ?? Data()),
            ownershipToken: token
        )
        if case let .retained(rec) = await performRollback(asset) { return rec }
        return nil
    }

    private func recordSettledAsset(_ token: UUID, removed: Bool = false) {
        if removed { ownedAssets[token]?.removed = true }
        settledAssetOrder.append(token)
        while settledAssetOrder.count > Self.maxSettledOwnedAssets {
            let evicted = settledAssetOrder.removeFirst()
            if let owned = ownedAssets[evicted], owned.committed || owned.removed { ownedAssets[evicted] = nil }
        }
    }

    private nonisolated static func isRemovalOutcomeSuccess(_ result: Result<Void, Error>) -> Bool {
        switch result {
        case .success: true
        case let .failure(err): (err as? IOSWorkspaceFailure) == .notFound
        }
    }

    private nonisolated static func verifyAssetItem(
        _ item: IOSWorkspaceFileItem, expectedID: Data, expectedSize: Int
    ) throws {
        guard !item.isSymlink, !item.isDirectory else { throw IOSWorkspaceFailure.invalidPath }
        if let identity = item.providerIdentity, identity != expectedID { throw IOSWorkspaceFailure.indeterminate }
        if let size = item.fileSize, size != expectedSize { throw IOSWorkspaceFailure.indeterminate }
    }

    nonisolated func receipt(_ asset: IOSStagedImageAsset, reason: IOSWorkspaceFailure) -> IOSAssetRecoveryReceipt {
        IOSAssetRecoveryReceipt(
            operationID: asset.operationID, targetLocation: asset.targetLocation,
            ownershipToken: asset.ownershipToken, reason: reason
        )
    }
}
