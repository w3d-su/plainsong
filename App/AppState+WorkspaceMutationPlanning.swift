import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    enum WorkspaceCreationKind { case file, folder }

    struct WorkspaceManagedSessionProof {
        let location: WorkspaceFileSystemLocation
        let identity: WorkspaceFileSystemIdentity
        let sha256Digest: String
    }

    struct WorkspaceSessionRelocationRecord {
        let session: DocumentSession
        let newLocation: WorkspaceFileSystemLocation
        let oldURL: URL
        let newURL: URL
        let identity: WorkspaceFileSystemIdentity
        let sha256Digest: String
        let wasCached: Bool
        let retirement: RetiredEditorDocumentSession?
        let hadLRUEntry: Bool
        let knownDiskHash: String?
        let knownDiskModificationDate: Date?
        let pendingExternalText: String?
        let pendingExternalFileVersion: ObservedRetainedFileVersion?
        let deferredExternalResolution: DeferredExternalChangeResolution?
        let wasDetached: Bool
        let hadExternalDiskInspection: Bool
    }

    struct WorkspaceRelocationPlan {
        let source: WorkspaceFileSystemLocation
        let destination: WorkspaceFileSystemLocation
        let expectation: WorkspaceItemMutationExpectation
        let records: [WorkspaceSessionRelocationRecord]
        let relocatedSessionPolicy: WorkspaceSessionLRUPolicy
    }

    struct PreparedWorkspaceRelocationCommit {
        let imageAuthorities: [ObjectIdentifier: PreparedEditorImageAssetDocumentAuthority]
    }

    struct WorkspaceTrashSessionRecord {
        let session: DocumentSession
        let oldLocation: WorkspaceFileSystemLocation
        let oldURL: URL
        let identity: WorkspaceFileSystemIdentity
        let sha256Digest: String
        let initialVersion: Int
        let deferredExternalResolution: DeferredExternalChangeResolution?
        let hadExternalDiskInspection: Bool
    }

    func workspaceRenameDestination(
        source: WorkspaceFileSystemLocation, newName: String
    ) throws -> WorkspaceFileSystemLocation {
        guard !newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              newName != ".", newName != "..", !newName.utf8.contains(0), !newName.utf8.contains(0x2F)
        else { throw WorkspaceMutationError.invalidName }
        // Before the document is fenced: whether a name this long is free cannot be proven.
        guard newName.utf16.count <= WorkspaceFileOperations.maximumNameLength
        else { throw WorkspaceFileOperationError.nameTooLong }
        var components = exactRelativePathComponents(source.relativePath)
        guard !components.isEmpty else { throw WorkspaceMutationError.workspaceRootIsImmutable }
        components[components.count - 1] = newName
        return try source.rootAuthority.location(relativePath: components.joined(separator: "/"))
    }

    func workspaceMoveDestination(
        source: WorkspaceFileSystemLocation, directoryRelativePath: String
    ) throws -> WorkspaceFileSystemLocation {
        guard let leaf = exactRelativePathComponents(source.relativePath).last else {
            throw WorkspaceMutationError.workspaceRootIsImmutable
        }
        let path = (exactRelativePathComponents(directoryRelativePath) + [leaf]).joined(separator: "/")
        return try source.rootAuthority.location(relativePath: path)
    }

    func prepareWorkspaceRelocationPlan(
        source: WorkspaceFileSystemLocation, destination: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceRelocationPlan {
        guard workspaceRootContext.workspaceSearchRootAuthority == source.rootAuthority,
              workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration
        else { throw WorkspaceMutationError.staleWorkspaceSnapshot(source.fileURL) }
        guard destination.rootAuthority == source.rootAuthority else {
            throw WorkspaceMutationError.itemOutsideWorkspace(destination.fileURL)
        }
        try validateWorkspaceMutationAvailability(source)
        let records = try workspaceSessionRelocationRecords(
            source: source, destination: destination, expectation: expectation
        )
        try validateWorkspaceRelocationDestinations(records, destination: destination)
        var relocatedPolicy = registry.sessionPolicy
        for record in records where record.hadLRUEntry {
            do { try relocatedPolicy.relocate(from: record.oldURL, to: record.newURL) } catch {
                throw WorkspaceMutationError.sessionDestinationConflict(record.newURL)
            }
        }
        return WorkspaceRelocationPlan(
            source: source, destination: destination, expectation: expectation,
            records: records, relocatedSessionPolicy: relocatedPolicy
        )
    }

    func prepareWorkspaceTrashRecords(
        source: WorkspaceFileSystemLocation, expectation: WorkspaceItemMutationExpectation
    ) throws -> [WorkspaceTrashSessionRecord] {
        guard workspaceRootContext.workspaceSearchRootAuthority == source.rootAuthority,
              workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration
        else { throw WorkspaceMutationError.staleWorkspaceSnapshot(source.fileURL) }
        try validateWorkspaceMutationAvailability(source)
        guard expectation.kind != .symbolicLink else { return [] }
        let isDir = expectation.kind == .directory
        return try workspaceMutationManagedSessions().compactMap { session -> WorkspaceTrashSessionRecord? in
            guard let proof = try affectedWorkspaceManagedSessionProof(
                for: session, source: source, expectation: expectation, sourceIsDirectory: isDir
            ) else { return nil }
            let oldURL = try validatedWorkspaceMutationOldURL(for: session, proof: proof)
            return WorkspaceTrashSessionRecord(
                session: session, oldLocation: proof.location, oldURL: oldURL,
                identity: proof.identity, sha256Digest: proof.sha256Digest, initialVersion: session.version,
                deferredExternalResolution: registry.exactURLRecord(
                    matching: oldURL,
                    matcher: exactFileURLSpellingMatches
                )?.deferredExternalResolution,
                hadExternalDiskInspection: registry.table[session: ObjectIdentifier(session)]
                    .externalDiskInspectionTask != nil
            )
        }.sorted { exactPathBytes($0.oldURL).lexicographicallyPrecedes(exactPathBytes($1.oldURL)) }
    }

    func workspaceSessionRelocationRecords(
        source: WorkspaceFileSystemLocation, destination: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation
    ) throws -> [WorkspaceSessionRelocationRecord] {
        guard expectation.kind != .symbolicLink else { return [] }
        let isDir = expectation.kind == .directory
        return try workspaceMutationManagedSessions().compactMap { session -> WorkspaceSessionRelocationRecord? in
            guard let proof = try affectedWorkspaceManagedSessionProof(
                for: session, source: source, expectation: expectation, sourceIsDirectory: isDir
            ) else { return nil }
            let oldURL = try validatedWorkspaceMutationOldURL(for: session, proof: proof)
            let newRel = isDir
                ? (exactRelativePathComponents(destination.relativePath)
                    + exactRelativePathComponents(proof.location.relativePath)
                    .dropFirst(exactRelativePathComponents(source.relativePath).count)).joined(separator: "/")
                : destination.relativePath
            let newLocation = try source.rootAuthority.location(relativePath: newRel)
            let cacheKeys = registry.warmSessionURLs(for: session)
            let retirements = registry.table.urls.compactMap { url, record -> (URL, RetiredEditorDocumentSession)? in
                guard let retirement = record.retiredSession, retirement.session === session else { return nil }
                return (url, retirement)
            }
            guard cacheKeys.count <= 1, cacheKeys.allSatisfy({ exactFileURLSpellingMatches($0, oldURL) }),
                  retirements.count <= 1, retirements.allSatisfy({ exactFileURLSpellingMatches($0.0, oldURL) })
            else { throw AppStateError.duplicateSessionOwnership(oldURL) }
            let urlRecord = registry.exactURLRecord(matching: oldURL, matcher: exactFileURLSpellingMatches)
            let pendingVersion = urlRecord?.pendingExternalFileVersion
            guard pendingVersion?.identity == nil || pendingVersion?.identity == proof.identity else {
                throw WorkspaceMutationError.staleWorkspaceSnapshot(oldURL)
            }
            return WorkspaceSessionRelocationRecord(
                session: session, newLocation: newLocation, oldURL: oldURL, newURL: newLocation.fileURL,
                identity: proof.identity, sha256Digest: proof.sha256Digest,
                wasCached: cacheKeys.count == 1, retirement: retirements.first?.1,
                hadLRUEntry: registry.sessionPolicy.dirtyState(for: oldURL) != nil,
                knownDiskHash: urlRecord?.lastKnownDiskHash,
                knownDiskModificationDate: urlRecord?.lastKnownDiskModificationDate,
                pendingExternalText: urlRecord?.pendingExternalText,
                pendingExternalFileVersion: pendingVersion,
                deferredExternalResolution: urlRecord?.deferredExternalResolution,
                wasDetached: urlRecord?.isDetached ?? false,
                hadExternalDiskInspection: registry.table[session: ObjectIdentifier(session)]
                    .externalDiskInspectionTask != nil
            )
        }.sorted { exactPathBytes($0.oldURL).lexicographicallyPrecedes(exactPathBytes($1.oldURL)) }
    }

    func exactRelativePathComponents(_ relativePath: String) -> [String] {
        relativePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    func exactPathBytes(_ url: URL) -> [UInt8] {
        Array(url.path(percentEncoded: false).utf8)
    }

    func workspaceMutationParentExpectation(
        for relativePath: String, tree: WorkspaceFileTree, rootAuthority: WorkspaceFileSystemRootAuthority
    ) -> WorkspaceItemMutationExpectation? {
        let components = exactRelativePathComponents(relativePath)
        guard !components.isEmpty else { return nil }
        let parentPath = components.dropLast().joined(separator: "/")
        guard !parentPath.isEmpty else { return rootAuthority.directoryMutationExpectation }
        guard let parentNode = firstNode(in: tree.root, relativePath: parentPath), parentNode.isDirectory else {
            return nil
        }
        return parentNode.mutationExpectation
    }

    func workspaceCreationDirectory(
        directoryID: WorkspaceFileNode.ID?, tree: WorkspaceFileTree, rootAuthority: WorkspaceFileSystemRootAuthority
    ) throws -> (relativePath: String, expectation: WorkspaceItemMutationExpectation) {
        guard let directoryID else { return ("", rootAuthority.directoryMutationExpectation) }
        guard let node = tree.node(id: directoryID), node.isDirectory else {
            throw WorkspaceMutationError.unavailableWorkspaceDirectory
        }
        if node.relativePath.isEmpty { return ("", rootAuthority.directoryMutationExpectation) }
        guard let expectation = node.mutationExpectation else {
            throw WorkspaceMutationError.unavailableWorkspaceDirectory
        }
        return (node.relativePath, expectation)
    }

    func workspaceMutationManagedSessions() -> [DocumentSession] {
        registry.sessions(from: [
            .windowDocuments, .warmCache, .retired, .editorBindings, .editorInstallations, .mutationRecovery,
        ])
    }

    /// Creation writes a staged item first, which a refused rename would leave behind, so the
    /// folder and the name are checked before it starts.
    func validateWorkspaceCreationDestination(
        _ destination: WorkspaceFileSystemLocation, kind: WorkspaceCreationKind
    ) throws {
        let folder = destination.fileURL.deletingLastPathComponent()
        do {
            try WorkspaceNoFollowItemInspector.requireParentAccepts(
                kind == .folder ? .directory : .regularFile, at: destination
            )
        } catch WorkspaceAnchoredFileSystemError.unsupportedVolume {
            throw WorkspaceMutationError.volumeCannotAddItems(folder)
        } catch WorkspaceAnchoredFileSystemError.writeNotPermitted, WorkspaceAnchoredFileSystemError.readOnlyVolume {
            throw WorkspaceMutationError.folderNotWritable(folder)
        }
        do {
            _ = try WorkspaceNoFollowItemInspector.inspect(at: destination)
        } catch WorkspaceAnchoredFileSystemError.missing {
            // An open document or a recovery can still own a name that is gone from the disk.
            return try validateWorkspaceMutationDestinationOwnership(destination)
        } catch {
            // Some volumes refuse a name this app accepts, such as one over 255 bytes.
            throw WorkspaceMutationError.nameNotChecked(destination.fileURL)
        }
        throw WorkspaceMutationError.itemAlreadyExists(destination.fileURL)
    }

    /// Destination ownership is App-global, not a side effect of finding a source session.
    /// An unopened source therefore cannot publish into a missing spelling still retained by a
    /// cached, retired, detached, editor-bound, LRU, prompt, or recovery owner.
    func validateWorkspaceMutationDestinationOwnership(
        _ destination: WorkspaceFileSystemLocation,
        excludingSessionIdentities: Set<ObjectIdentifier> = [],
        excludingSourceURLs: [URL] = []
    ) throws {
        let caseSensitive = try WorkspaceNoFollowItemInspector.parentIsCaseSensitive(of: destination)
        let destKey = workspaceSaveCopyAliasKey(destination.relativePath, parentIsCaseSensitive: caseSensitive)
        for session in workspaceMutationManagedSessions()
            where !excludingSessionIdentities.contains(ObjectIdentifier(session))
        {
            if let url = sessionStateURL(for: session),
               let rel = try? destination.rootAuthority.relativePath(forFileURL: url),
               workspaceMutationDestination(destKey, owns: rel, parentIsCaseSensitive: caseSensitive)
            { throw WorkspaceMutationError.sessionDestinationConflict(destination.fileURL) }
        }
        for ownedURL in workspaceMutationOwnedStateURLs()
            where !excludingSourceURLs.contains(where: { exactFileURLSpellingMatches($0, ownedURL) })
        {
            if let rel = try? destination.rootAuthority.relativePath(forFileURL: ownedURL),
               workspaceMutationDestination(destKey, owns: rel, parentIsCaseSensitive: caseSensitive)
            { throw WorkspaceMutationError.sessionDestinationConflict(destination.fileURL) }
        }
    }

    func workspaceMutationDestination(
        _ destinationKey: String, owns candidateRelativePath: String, parentIsCaseSensitive: Bool
    ) -> Bool {
        let candidateKey = workspaceSaveCopyAliasKey(
            candidateRelativePath,
            parentIsCaseSensitive: parentIsCaseSensitive
        )
        return workspaceMutationRelativePathIsAffected(candidateKey, source: destinationKey, sourceIsDirectory: true)
            || workspaceMutationRelativePathIsAffected(destinationKey, source: candidateKey, sourceIsDirectory: true)
    }

    func workspaceMutationOwnedStateURLs() -> [URL] {
        registry.sessionPolicy.warmURLsInLeastRecentOrder
            + Array(registry.table.urls.keys)
            + registry.table.sessions.values.compactMap { $0.indeterminateWriteContext?.location.fileURL }
            + registry.table.sessions.values.compactMap { $0.textRecoveryContext?.originalURL }
            + registry.pendingWorkspaceMutationTextRecoveryRecords.map(\.originalURL)
            + registry.pendingWorkspaceMutationOperationRecoveryRecords.flatMap(\.workspaceOwnedCandidateDisplayURLs)
            + registry.workspaceMutationOperationRecoveryRecords.values.flatMap(\.workspaceOwnedCandidateDisplayURLs)
            + registry.workspaceMutationRecoveries.values.flatMap { $0.retainedCandidateLocations.map(\.fileURL) }
            + [windowState.externalChangePrompt?.fileURL, windowState.missingFilePrompt?.fileURL].compactMap(\.self)
    }

    private func validateWorkspaceMutationAvailability(_ source: WorkspaceFileSystemLocation) throws {
        try validateWorkspaceMutationRecoveryStoresLoaded(at: source.fileURL)
        guard !source.relativePath.isEmpty else { throw WorkspaceMutationError.workspaceRootIsImmutable }
        guard registry.workspaceMutationNamespaceDepth == 0
        else { throw WorkspaceMutationError.operationAlreadyInProgress }
        guard workspaceRootContext.workspaceImageAssetInsertionCount == 0
        else { throw WorkspaceMutationError.imageInsertionInProgress }
    }

    private func affectedWorkspaceManagedSessionProof(
        for session: DocumentSession, source: WorkspaceFileSystemLocation,
        expectation: WorkspaceItemMutationExpectation, sourceIsDirectory: Bool
    ) throws -> WorkspaceManagedSessionProof? {
        guard let proof = workspaceManagedSessionProof(for: session, rootAuthority: source.rootAuthority) else {
            if let stateURL = sessionStateURL(for: session),
               let rel = try? source.rootAuthority.relativePath(forFileURL: stateURL),
               workspaceMutationRelativePathIsAffected(
                   rel,
                   source: source.relativePath,
                   sourceIsDirectory: sourceIsDirectory
               )
            { throw WorkspaceMutationError.unprovenSessionAuthority(stateURL) }
            return nil
        }
        guard workspaceMutationRelativePathIsAffected(
            proof.location.relativePath, source: source.relativePath, sourceIsDirectory: sourceIsDirectory
        ) else { return nil }
        if !sourceIsDirectory, proof.identity != expectation.identity {
            throw WorkspaceMutationError.staleWorkspaceSnapshot(source.fileURL)
        }
        return proof
    }

    private func workspaceManagedSessionProof(
        for session: DocumentSession, rootAuthority: WorkspaceFileSystemRootAuthority
    ) -> WorkspaceManagedSessionProof? {
        let id = ObjectIdentifier(session)
        if let binding = registry.table[session: id].anchoredFileBinding,
           binding.location.rootAuthority == rootAuthority
        {
            return .init(location: binding.location, identity: binding.identity, sha256Digest: binding.sha256Digest)
        }
        if case let .proven(proof)? = registry.table[session: id].unanchoredOwnershipProof,
           let loc = proof.installedWorkspaceLocation?.rootAuthority == rootAuthority
           ? proof.installedWorkspaceLocation : (proof.location.rootAuthority == rootAuthority ? proof.location : nil)
        { return .init(location: loc, identity: proof.identity, sha256Digest: proof.sha256Digest) }
        return nil
    }

    private func validatedWorkspaceMutationOldURL(
        for session: DocumentSession, proof: WorkspaceManagedSessionProof
    ) throws -> URL {
        let id = ObjectIdentifier(session)
        let fallback = sessionStateURL(for: session) ?? proof.location.fileURL
        guard registry.table[session: id].indeterminateWrite == nil,
              registry.table[session: id].indeterminateWriteContext == nil,
              !registry.table[session: id].hasIndeterminateMutation
        else { throw WorkspaceMutationError.indeterminateSession(fallback) }
        guard !hasPendingEditorSource(for: session) else { throw AppStateError.pendingEditorSource(fallback) }
        guard let oldURL = sessionStateURL(for: session) else {
            throw WorkspaceMutationError.unprovenSessionAuthority(proof.location.fileURL)
        }
        guard !(registry.exactURLRecord(matching: oldURL, matcher: exactFileURLSpellingMatches)?.isDetached ?? false)
        else {
            throw AppStateError.missingFile(oldURL)
        }
        return oldURL
    }

    private func validateWorkspaceRelocationDestinations(
        _ records: [WorkspaceSessionRelocationRecord], destination: WorkspaceFileSystemLocation
    ) throws {
        let relocatingIDs = Set(records.map { ObjectIdentifier($0.session) })
        try validateWorkspaceMutationDestinationOwnership(
            destination, excludingSessionIdentities: relocatingIDs, excludingSourceURLs: records.map(\.oldURL)
        )
        let existingBuckets: [[URL]] = [
            Array(registry.table.urls.keys),
            [windowState.externalChangePrompt?.fileURL, windowState.missingFilePrompt?.fileURL].compactMap(\.self),
        ]
        var destinationKeys = Set<[UInt8]>()
        for record in records {
            let newURL = record.newURL
            guard destinationKeys.insert(exactPathBytes(newURL)).inserted,
                  registry.sessionPolicy.dirtyState(for: newURL) == nil,
                  !records.contains(where: { exactFileURLSpellingMatches($0.oldURL, newURL) }),
                  !existingBuckets.contains(where: { $0.contains { exactFileURLSpellingMatches($0, newURL) } }),
                  !workspaceMutationManagedSessions().contains(where: { session in
                      !relocatingIDs.contains(ObjectIdentifier(session))
                          && sessionStateURL(for: session).map { exactFileURLSpellingMatches($0, newURL) } == true
                  })
            else { throw WorkspaceMutationError.sessionDestinationConflict(newURL) }
        }
    }
}

func workspaceMutationRelativePathIsAffected(_ candidate: String, source: String, sourceIsDirectory: Bool) -> Bool {
    let candidateParts = candidate.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    let sourceParts = source.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    guard sourceIsDirectory ? candidateParts.count >= sourceParts.count : candidateParts.count == sourceParts.count
    else { return false }
    return zip(candidateParts, sourceParts).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
}
