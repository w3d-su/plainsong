import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    enum WorkspaceCreationKind { case file, folder }

    struct WorkspaceManagedSessionProof {
        let location: FSLocation, identity: WorkspaceFileSystemIdentity, sha256Digest: String
    }

    struct WorkspaceSessionRelocationRecord {
        let session: DocumentSession, newLocation: FSLocation, oldURL: URL, newURL: URL
        let identity: WorkspaceFileSystemIdentity, sha256Digest: String
        let wasCached: Bool, retirement: RetiredEditorDocumentSession?, hadLRUEntry: Bool
        let urlRecord: ManagedURLRecord?, hadExternalDiskInspection: Bool
    }

    struct WorkspaceRelocationPlan {
        let source: FSLocation, destination: FSLocation, expectation: ItemExp
        let records: [WorkspaceSessionRelocationRecord], relocatedSessionPolicy: WorkspaceSessionLRUPolicy
    }

    struct PreparedWorkspaceRelocationCommit {
        let imageAuthorities: [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority]
    }

    struct WorkspaceTrashSessionRecord {
        let session: DocumentSession, oldLocation: FSLocation, oldURL: URL
        let identity: WorkspaceFileSystemIdentity, sha256Digest: String, initialVersion: Int
        let deferredExternalResolution: DeferredExternalChangeResolution?, hadExternalDiskInspection: Bool
    }

    func workspaceRenameDestination(source: FSLocation, newName: String) throws -> FSLocation {
        guard !newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              newName != ".", newName != "..", !newName.utf8.contains(0), !newName.utf8.contains(0x2F)
        else { throw MutErr.invalidName }
        var components = exactRelativePathComponents(source.relativePath)
        guard !components.isEmpty else { throw MutErr.workspaceRootIsImmutable }
        components[components.count - 1] = newName
        return try source.rootAuthority.location(relativePath: components.joined(separator: "/"))
    }

    func workspaceMoveDestination(source: FSLocation, directoryRelativePath: String) throws -> FSLocation {
        guard let leaf = exactRelativePathComponents(source.relativePath).last
        else { throw MutErr.workspaceRootIsImmutable }
        return try source.rootAuthority.location(
            relativePath: (exactRelativePathComponents(directoryRelativePath) + [leaf]).joined(separator: "/")
        )
    }

    func prepareWorkspaceRelocationPlan(
        source: FSLocation, destination: FSLocation, expectation: ItemExp
    ) throws -> WorkspaceRelocationPlan {
        try validateWorkspaceMutationSource(source)
        guard destination.rootAuthority == source.rootAuthority
        else { throw MutErr.itemOutsideWorkspace(destination.fileURL) }
        let records = try workspaceSessionRelocationRecords(
            source: source,
            destination: destination,
            expectation: expectation
        )
        try validateWorkspaceRelocationDestinations(records, destination: destination)
        var policy = registry.sessionPolicy
        for record in records where record.hadLRUEntry {
            do {
                try policy.relocate(from: record.oldURL, to: record.newURL)
            } catch { throw MutErr.sessionDestinationConflict(record.newURL) }
        }
        return .init(
            source: source,
            destination: destination,
            expectation: expectation,
            records: records,
            relocatedSessionPolicy: policy
        )
    }

    func prepareWorkspaceTrashRecords(source: FSLocation,
                                      expectation: ItemExp) throws -> [WorkspaceTrashSessionRecord]
    {
        try validateWorkspaceMutationSource(source)
        return try affectedWorkspaceSessions(source: source, expectation: expectation).map { item in
            .init(
                session: item.session, oldLocation: item.proof.location, oldURL: item.oldURL,
                identity: item.proof.identity, sha256Digest: item.proof.sha256Digest,
                initialVersion: item.session.version,
                deferredExternalResolution: registry.exactURLRecord(matching: item.oldURL)?.deferredExternalResolution,
                hadExternalDiskInspection: registry[item.session].externalDiskInspectionTask != nil
            )
        }
    }

    func workspaceSessionRelocationRecords(
        source: FSLocation, destination: FSLocation, expectation: ItemExp
    ) throws -> [WorkspaceSessionRelocationRecord] {
        let isDir = expectation.kind == .directory, srcCount = exactRelativePathComponents(source.relativePath).count
        let dstParts = exactRelativePathComponents(destination.relativePath)
        return try affectedWorkspaceSessions(source: source, expectation: expectation).map { item in
            let (session, proof, oldURL) = (item.session, item.proof, item.oldURL)
            let newRel = isDir
                ? (dstParts + exactRelativePathComponents(proof.location.relativePath).dropFirst(srcCount))
                .joined(separator: "/")
                : destination.relativePath
            let newLoc = try source.rootAuthority.location(relativePath: newRel)
            let cacheKeys = registry.warmSessionURLs(for: session)
            let retirements = registry.table.urls.compactMap { url, rec -> (URL, RetiredEditorDocumentSession)? in
                rec.retiredSession.flatMap { $0.session === session ? (url, $0) : nil }
            }
            guard cacheKeys.count <= 1, cacheKeys.allSatisfy({ $0.matchesPath(oldURL) }),
                  retirements.count <= 1, retirements.allSatisfy({ $0.0.matchesPath(oldURL) })
            else { throw AppStateError.duplicateSessionOwnership(oldURL) }
            let urlRec = registry.exactURLRecord(matching: oldURL)
            let pendingID = urlRec?.pendingExternalFileVersion?.identity
            guard pendingID == nil || pendingID == proof.identity else { throw MutErr.staleWorkspaceSnapshot(oldURL) }
            return .init(
                session: session, newLocation: newLoc, oldURL: oldURL, newURL: newLoc.fileURL,
                identity: proof.identity, sha256Digest: proof.sha256Digest,
                wasCached: cacheKeys.count == 1, retirement: retirements.first?.1,
                hadLRUEntry: registry.sessionPolicy.dirtyState(for: oldURL) != nil,
                urlRecord: urlRec, hadExternalDiskInspection: registry[session].externalDiskInspectionTask != nil
            )
        }
    }

    func exactRelativePathComponents(_ relativePath: String) -> [String] {
        relativePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    func exactPathBytes(_ url: URL) -> [UInt8] {
        Array(url.path(percentEncoded: false).utf8)
    }

    func workspaceMutationParentExpectation(
        for relativePath: String, tree: WorkspaceFileTree, rootAuthority: FSRootAuthority
    ) -> ItemExp? {
        let components = exactRelativePathComponents(relativePath)
        guard !components.isEmpty else { return nil }
        let parentPath = components.dropLast().joined(separator: "/")
        guard !parentPath.isEmpty else { return rootAuthority.directoryMutationExpectation }
        guard let node = firstNode(in: tree.root, relativePath: parentPath), node.isDirectory else { return nil }
        return node.mutationExpectation
    }

    func workspaceCreationDirectory(
        directoryID: WorkspaceFileNode.ID?, tree: WorkspaceFileTree, rootAuthority: FSRootAuthority
    ) throws -> (relativePath: String, expectation: ItemExp) {
        guard let directoryID else { return ("", rootAuthority.directoryMutationExpectation) }
        guard let node = tree.node(id: directoryID),
              node.isDirectory else { throw MutErr.unavailableWorkspaceDirectory }
        if node.relativePath.isEmpty { return ("", rootAuthority.directoryMutationExpectation) }
        guard let exp = node.mutationExpectation else { throw MutErr.unavailableWorkspaceDirectory }
        return (node.relativePath, exp)
    }

    func workspaceMutationManagedSessions() -> [DocumentSession] {
        registry
            .sessions(from: RegistrySessionSource.allManaged)
    }

    func validateWorkspaceMutationDestinationOwnership(
        _ destination: FSLocation, excludingSessionIdentities: Set<ObjectIdentifier> = [],
        excludingSourceURLs: [URL] = []
    ) throws {
        let caseSensitive = try WorkspaceNoFollowItemInspector.parentIsCaseSensitive(of: destination)
        let destKey = workspaceSaveCopyAliasKey(destination.relativePath, parentIsCaseSensitive: caseSensitive)
        let sessionURLs = workspaceMutationManagedSessions()
            .filter { !excludingSessionIdentities.contains(ObjectIdentifier($0)) }
            .compactMap { sessionStateURL(for: $0) }
        let ownedURLs = workspaceMutationOwnedStateURLs()
            .filter { url in !excludingSourceURLs.contains { $0.matchesPath(url) } }
        for url in sessionURLs + ownedURLs {
            if let rel = try? destination.rootAuthority.relativePath(forFileURL: url),
               workspaceMutationDestination(destKey, owns: rel, parentIsCaseSensitive: caseSensitive)
            { throw MutErr.sessionDestinationConflict(destination.fileURL) }
        }
    }

    func workspaceMutationDestination(
        _ destinationKey: String,
        owns candidateRelativePath: String,
        parentIsCaseSensitive: Bool
    ) -> Bool {
        let key = workspaceSaveCopyAliasKey(candidateRelativePath, parentIsCaseSensitive: parentIsCaseSensitive)
        return workspaceMutationRelativePathIsAffected(key, source: destinationKey, sourceIsDirectory: true)
            || workspaceMutationRelativePathIsAffected(destinationKey, source: key, sourceIsDirectory: true)
    }

    func workspaceMutationOwnedStateURLs() -> [URL] {
        registry.sessionPolicy.warmURLsInLeastRecentOrder + Array(registry.table.urls.keys)
            + registry.table.sessions.values.compactMap { $0.indeterminateWriteContext?.location.fileURL }
            + registry.table.sessions.values.compactMap { $0.textRecoveryContext?.originalURL }
            + registry.pendingTextRecoveryRecords.map(\.originalURL)
            + registry.pendingOpRecoveryRecords.flatMap(\.workspaceOwnedCandidateDisplayURLs)
            + registry.opRecoveryRecords.values.flatMap(\.workspaceOwnedCandidateDisplayURLs)
            + registry.mutationRecoveries.values.flatMap { $0.retainedCandidateLocations.map(\.fileURL) }
            + windowState.saveBlockingPromptURLs
    }

    private func validateWorkspaceMutationSource(_ source: FSLocation) throws {
        guard workspaceRootContext.workspaceSearchRootAuthority == source.rootAuthority,
              workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration
        else { throw MutErr.staleWorkspaceSnapshot(source.fileURL) }
        try validateWorkspaceMutationRecoveryStoresLoaded(at: source.fileURL)
        guard !source.relativePath.isEmpty else { throw MutErr.workspaceRootIsImmutable }
        guard registry.workspaceMutationNamespaceDepth == 0 else { throw MutErr.operationAlreadyInProgress }
        guard workspaceRootContext.workspaceImageAssetInsertionCount == 0 else { throw MutErr.imageInsertionInProgress }
    }

    private struct AffectedSession { let session: DocumentSession, proof: WorkspaceManagedSessionProof, oldURL: URL }

    private func affectedWorkspaceSessions(source: FSLocation, expectation: ItemExp) throws -> [AffectedSession] {
        guard expectation.kind != .symbolicLink else { return [] }
        let isDir = expectation.kind == .directory
        return try workspaceMutationManagedSessions().compactMap { session in
            guard let proof = try affectedManagedSessionProof(
                for: session, source: source, expectation: expectation, isDir: isDir
            ) else { return nil }
            return try .init(session: session, proof: proof, oldURL: validatedOldURL(for: session, proof: proof))
        }.sorted { exactPathBytes($0.oldURL).lexicographicallyPrecedes(exactPathBytes($1.oldURL)) }
    }

    private func affectedManagedSessionProof(
        for session: DocumentSession, source: FSLocation, expectation: ItemExp, isDir: Bool
    ) throws -> WorkspaceManagedSessionProof? {
        let rec = registry[session], proof: WorkspaceManagedSessionProof?
        if let binding = rec.anchoredFileBinding, binding.location.rootAuthority == source.rootAuthority {
            proof = .init(location: binding.location, identity: binding.identity, sha256Digest: binding.sha256Digest)
        } else if case let .proven(own)? = rec.unanchoredOwnershipProof,
                  let loc = own.installedWorkspaceLocation?.rootAuthority == source.rootAuthority
                  ? own.installedWorkspaceLocation
                  : (own.location.rootAuthority == source.rootAuthority ? own.location : nil)
        {
            proof = .init(location: loc, identity: own.identity, sha256Digest: own.sha256Digest)
        } else { proof = nil }
        guard let proof else {
            if let stateURL = sessionStateURL(for: session),
               let rel = try? source.rootAuthority.relativePath(forFileURL: stateURL),
               workspaceMutationRelativePathIsAffected(rel, source: source.relativePath, sourceIsDirectory: isDir)
            { throw MutErr.unprovenSessionAuthority(stateURL) }
            return nil
        }
        guard workspaceMutationRelativePathIsAffected(
            proof.location.relativePath,
            source: source.relativePath,
            sourceIsDirectory: isDir
        )
        else { return nil }
        if !isDir, proof.identity != expectation.identity { throw MutErr.staleWorkspaceSnapshot(source.fileURL) }
        return proof
    }

    private func validatedOldURL(for session: DocumentSession, proof: WorkspaceManagedSessionProof) throws -> URL {
        let rec = registry[session], fallback = sessionStateURL(for: session) ?? proof.location.fileURL
        guard rec.indeterminateWrite == nil, rec.indeterminateWriteContext == nil, !rec.hasIndeterminateMutation else {
            throw MutErr.indeterminateSession(fallback)
        }
        guard !hasPendingEditorSource(for: session) else { throw AppStateError.pendingEditorSource(fallback) }
        guard let oldURL = sessionStateURL(for: session)
        else { throw MutErr.unprovenSessionAuthority(proof.location.fileURL) }
        guard !(registry.exactURLRecord(matching: oldURL)?.isDetached ?? false)
        else { throw AppStateError.missingFile(oldURL) }
        return oldURL
    }

    private func validateWorkspaceRelocationDestinations(
        _ records: [WorkspaceSessionRelocationRecord],
        destination: FSLocation
    ) throws {
        let relocatingIDs = Set(records.map { ObjectIdentifier($0.session) })
        try validateWorkspaceMutationDestinationOwnership(
            destination, excludingSessionIdentities: relocatingIDs, excludingSourceURLs: records.map(\.oldURL)
        )
        let existingURLs = Array(registry.table.urls.keys) + windowState.saveBlockingPromptURLs
        var seenKeys = Set<[UInt8]>()
        for record in records {
            let newURL = record.newURL
            guard seenKeys.insert(exactPathBytes(newURL)).inserted,
                  registry.sessionPolicy.dirtyState(for: newURL) == nil,
                  !records.contains(where: { $0.oldURL.matchesPath(newURL) }),
                  !existingURLs.contains(where: { $0.matchesPath(newURL) }),
                  !workspaceMutationManagedSessions().contains(where: {
                      !relocatingIDs.contains(ObjectIdentifier($0)) && sessionStateURL(for: $0)?
                          .matchesPath(newURL) == true
                  })
            else { throw MutErr.sessionDestinationConflict(newURL) }
        }
    }
}

func workspaceMutationRelativePathIsAffected(_ candidate: String, source: String, sourceIsDirectory: Bool) -> Bool {
    let cParts = candidate.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    let sParts = source.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    guard sourceIsDirectory ? cParts.count >= sParts.count : cParts.count == sParts.count else { return false }
    return zip(cParts, sParts).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
}
