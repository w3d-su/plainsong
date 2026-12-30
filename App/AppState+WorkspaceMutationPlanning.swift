import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor extension AppState {
    enum WorkspaceCreationKind { case file, folder }

    struct WorkspaceManagedSessionProof {
        let location: FSLocation, identity: WSFileID, sha256Digest: String
    }

    struct WorkspaceSessionRelocationRecord {
        let session: DocumentSession, newLocation: FSLocation, oldURL: URL, newURL: URL
        let identity: WSFileID, sha256Digest: String
        let wasCached: Bool, retirement: RetiredEditorDocumentSession?, hadLRUEntry: Bool
        let urlRecord: ManagedURLRecord?, hadExternalDiskInspection: Bool
    }

    struct WorkspaceRelocationPlan {
        let source: FSLocation, destination: FSLocation, expectation: ItemExp
        let records: [WorkspaceSessionRelocationRecord], relocatedSessionPolicy: WorkspaceSessionLRUPolicy
    }

    struct PreparedWorkspaceRelocationCommit { let imageAuthorities: [ObjectIdentifier: PrepImgAuth] }

    struct WorkspaceTrashSessionRecord {
        let session: DocumentSession, oldLocation: FSLocation, oldURL: URL
        let identity: WSFileID, sha256Digest: String, initialVersion: Int
        let deferredExternalResolution: DeferredExternalChangeResolution?, hadExternalDiskInspection: Bool
    }

    func prepareWorkspaceRelocationPlan(
        source: FSLocation, destination: FSLocation, expectation: ItemExp
    ) throws -> WorkspaceRelocationPlan {
        try validateWorkspaceMutationSource(source)
        guard destination.rootAuthority == source.rootAuthority else {
            throw MutErr.itemOutsideWorkspace(destination.fileURL)
        }
        let isDir = expectation.kind == .directory, srcCount = editorImagePathComps(source.relativePath).count
        let dstParts = editorImagePathComps(destination.relativePath), reg = registry
        let records: [WorkspaceSessionRelocationRecord] = try affectedWorkspaceSessions(
            source: source, expectation: expectation
        ).map { item in
            let (ses, proof, oldURL) = (item.session, item.proof, item.oldURL); let newRel = isDir
                ? (dstParts + editorImagePathComps(proof.location.relativePath).dropFirst(srcCount))
                .joined(separator: "/")
                : destination.relativePath
            let newLoc = try source.rootAuthority.location(relativePath: newRel)
            let cacheKeys = reg.warmSessionURLs(for: ses)
            let rets = reg.table.urls.compactMap { url, rec -> (URL, RetiredEditorDocumentSession)? in
                rec.retiredSession.flatMap { $0.session === ses ? (url, $0) : nil }
            }
            guard cacheKeys.count <= 1, cacheKeys.allSatisfy({ $0.matchesPath(oldURL) }),
                  rets.count <= 1, rets.allSatisfy({ $0.0.matchesPath(oldURL) })
            else { throw AppStateError.duplicateSessionOwnership(oldURL) }
            let urlRec = reg.exactURLRecord(matching: oldURL), pendingID = urlRec?.pendingExternalFileVersion?.identity
            guard pendingID == nil || pendingID == proof.identity else { throw MutErr.staleWorkspaceSnapshot(oldURL) }
            return .init(session: ses, newLocation: newLoc, oldURL: oldURL, newURL: newLoc.fileURL,
                         identity: proof.identity, sha256Digest: proof.sha256Digest,
                         wasCached: cacheKeys.count == 1, retirement: rets.first?.1,
                         hadLRUEntry: reg.sessionPolicy.dirtyState(for: oldURL) != nil, urlRecord: urlRec,
                         hadExternalDiskInspection: reg[ses].externalDiskInspectionTask != nil)
        }
        try validateRelocationDestinations(records, destination: destination); var policy = reg.sessionPolicy
        for rec in records where rec.hadLRUEntry {
            do { try policy.relocate(from: rec.oldURL, to: rec.newURL) } catch {
                throw MutErr.sessionDestinationConflict(rec.newURL)
            }
        }
        return .init(source: source, destination: destination, expectation: expectation, records: records,
                     relocatedSessionPolicy: policy)
    }

    func prepareWorkspaceTrashRecords(
        source: FSLocation, expectation: ItemExp
    ) throws -> [WorkspaceTrashSessionRecord] {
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

    func workspaceMutationManagedSessions() -> [DocumentSession] {
        registry.sessions(from: RegistrySessionSource.allManaged)
    }

    func validateWorkspaceMutationDestinationOwnership(
        _ destination: FSLocation, excludingSessionIdentities: Set<ObjectIdentifier> = [],
        excludingSourceURLs: [URL] = []
    ) throws {
        let cs = try WorkspaceNoFollowItemInspector.parentIsCaseSensitive(of: destination)
        let destKey = workspaceSaveCopyAliasKey(destination.relativePath, parentIsCaseSensitive: cs)
        let sessionURLs = workspaceMutationManagedSessions()
            .filter { !excludingSessionIdentities.contains(ObjectIdentifier($0)) }
            .compactMap { sessionStateURL(for: $0) }
        let ownedURLs = workspaceMutationOwnedStateURLs()
            .filter { url in !excludingSourceURLs.contains { $0.matchesPath(url) } }
        for url in sessionURLs + ownedURLs {
            if let rel = try? destination.rootAuthority.relativePath(forFileURL: url),
               workspaceMutationDestination(destKey, owns: rel, parentIsCaseSensitive: cs)
            { throw MutErr.sessionDestinationConflict(destination.fileURL) }
        }
    }

    func workspaceMutationDestination(
        _ destinationKey: String, owns candidateRelativePath: String, parentIsCaseSensitive: Bool
    ) -> Bool {
        let key = workspaceSaveCopyAliasKey(candidateRelativePath, parentIsCaseSensitive: parentIsCaseSensitive)
        return workspaceMutationRelativePathIsAffected(key, source: destinationKey, sourceIsDirectory: true)
            || workspaceMutationRelativePathIsAffected(destinationKey, source: key, sourceIsDirectory: true)
    }

    func workspaceMutationOwnedStateURLs() -> [URL] {
        let reg = registry; return reg.sessionPolicy.warmURLsInLeastRecentOrder + Array(reg.table.urls.keys)
            + reg.table.sessions.values.compactMap { $0.indeterminateWriteContext?.location.fileURL }
            + reg.table.sessions.values.compactMap { $0.textRecoveryContext?.originalURL }
            + reg.pendingWorkspaceMutationTextRecoveryRecords.map(\.originalURL)
            + reg.pendingWorkspaceMutationOperationRecoveryRecords.flatMap(\.workspaceOwnedCandidateDisplayURLs)
            + reg.workspaceMutationOperationRecoveryRecords.values.flatMap(\.workspaceOwnedCandidateDisplayURLs)
            + reg.workspaceMutationRecoveries.values.flatMap { $0.retainedCandidateLocations.map(\.fileURL) }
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
        return try workspaceMutationManagedSessions().compactMap { ses -> AffectedSession? in
            guard let proof = try affectedProof(for: ses, source: source, exp: expectation, isDir: isDir) else {
                return nil
            }
            let rec = registry[ses], fb = sessionStateURL(for: ses) ?? proof.location.fileURL
            guard rec.indeterminateWrite == nil, rec.indeterminateWriteContext == nil, !rec.hasIndeterminateMutation
            else { throw MutErr.indeterminateSession(fb) }
            guard !hasPendingEditorSource(for: ses) else { throw AppStateError.pendingEditorSource(fb) }
            guard let oldURL = sessionStateURL(for: ses)
            else { throw MutErr.unprovenSessionAuthority(proof.location.fileURL) }
            guard !(registry.exactURLRecord(matching: oldURL)?.isDetached ?? false) else {
                throw AppStateError.missingFile(oldURL)
            }
            return .init(session: ses, proof: proof, oldURL: oldURL)
        }.sorted {
            $0.oldURL.path(percentEncoded: false).utf8
                .lexicographicallyPrecedes($1.oldURL.path(percentEncoded: false).utf8)
        }
    }

    private func affectedProof(
        for ses: DocumentSession, source: FSLocation, exp: ItemExp, isDir: Bool
    ) throws -> WorkspaceManagedSessionProof? {
        let rec = registry[ses], proof: WorkspaceManagedSessionProof?
        if let binding = rec.anchoredFileBinding, binding.location.rootAuthority == source.rootAuthority {
            proof = .init(location: binding.location, identity: binding.identity, sha256Digest: binding.sha256Digest)
        } else if case let .proven(own)? = rec.unanchoredOwnershipProof,
                  let loc = own.installedWorkspaceLocation?.rootAuthority == source.rootAuthority
                  ? own.installedWorkspaceLocation
                  : (own.location.rootAuthority == source.rootAuthority ? own.location : nil)
        { proof = .init(location: loc, identity: own.identity, sha256Digest: own.sha256Digest) } else { proof = nil }
        guard let proof else {
            if let url = sessionStateURL(for: ses), let rel = try? source.rootAuthority.relativePath(forFileURL: url),
               workspaceMutationRelativePathIsAffected(rel, source: source.relativePath, sourceIsDirectory: isDir)
            { throw MutErr.unprovenSessionAuthority(url) }
            return nil
        }
        guard workspaceMutationRelativePathIsAffected(proof.location.relativePath, source: source.relativePath,
                                                      sourceIsDirectory: isDir) else { return nil }
        if !isDir, proof.identity != exp.identity { throw MutErr.staleWorkspaceSnapshot(source.fileURL) }
        return proof
    }

    private func validateRelocationDestinations(
        _ records: [WorkspaceSessionRelocationRecord],
        destination: FSLocation
    ) throws {
        let relocIDs = Set(records.map { ObjectIdentifier($0.session) })
        try validateWorkspaceMutationDestinationOwnership(destination, excludingSessionIdentities: relocIDs,
                                                          excludingSourceURLs: records.map(\.oldURL))
        let existing = Array(registry.table.urls.keys) + windowState.saveBlockingPromptURLs
        var seen = Set<[UInt8]>()
        for rec in records {
            let dst = rec.newURL
            guard seen.insert(Array(dst.path(percentEncoded: false).utf8)).inserted,
                  registry.sessionPolicy.dirtyState(for: dst) == nil,
                  !records.contains(where: { $0.oldURL.matchesPath(dst) }),
                  !existing.contains(where: { $0.matchesPath(dst) }),
                  !workspaceMutationManagedSessions().contains(where: {
                      !relocIDs.contains(ObjectIdentifier($0)) && sessionStateURL(for: $0)?.matchesPath(dst) == true
                  }) else { throw MutErr.sessionDestinationConflict(dst) }
        }
    }
}

func workspaceMutationRelativePathIsAffected(_ candidate: String, source: String, sourceIsDirectory: Bool) -> Bool {
    let cParts = editorImagePathComps(candidate), sParts = editorImagePathComps(source)
    guard sourceIsDirectory ? cParts.count >= sParts.count : cParts.count == sParts.count else { return false }
    return zip(cParts, sParts).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
}
