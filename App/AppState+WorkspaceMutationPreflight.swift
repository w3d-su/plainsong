import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    enum WorkspaceCreationKind { case file, folder }

    struct WorkspaceCreationDirectory {
        let relativePath: String
        let expectation: WorkspaceItemMutationExpectation
    }

    func exactRelativePath(_ candidate: String, isAffectedBy source: String, sourceIsDirectory: Bool) -> Bool {
        workspaceMutationRelativePathIsAffected(candidate, source: source, sourceIsDirectory: sourceIsDirectory)
    }

    func relocatedRelativePath(
        _ candidate: String, from source: String, to destination: String, sourceIsDirectory: Bool
    ) -> String {
        guard sourceIsDirectory else { return destination }
        let c = exactRelativePathComponents(candidate)
        let s = exactRelativePathComponents(source)
        return (exactRelativePathComponents(destination) + c.dropFirst(s.count)).joined(separator: "/")
    }

    func exactRelativePathComponents(_ relativePath: String) -> [String] {
        relativePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    func exactPathBytes(_ url: URL) -> [UInt8] { Array(url.path(percentEncoded: false).utf8) }

    func exactURLValue<Value>(in values: [URL: Value], at url: URL) -> Value? {
        values.first { exactFileURLSpellingMatches($0.key, url) }?.value
    }

    func removeExactURLValue(in values: inout [URL: some Any], at url: URL) {
        if let key = values.keys.first(where: { exactFileURLSpellingMatches($0, url) }) { values[key] = nil }
    }

    func workspaceMutationParentExpectation(
        for relativePath: String, tree: WorkspaceFileTree, rootAuthority: WorkspaceFileSystemRootAuthority
    ) -> WorkspaceItemMutationExpectation? {
        let components = exactRelativePathComponents(relativePath)
        guard !components.isEmpty else { return nil }
        let parentPath = components.dropLast().joined(separator: "/")
        guard !parentPath.isEmpty else { return rootAuthority.directoryMutationExpectation }
        guard let parentNode = firstNode(in: tree.root, relativePath: parentPath), parentNode.isDirectory else { return nil }
        return parentNode.mutationExpectation
    }

    func workspaceCreationDirectory(
        directoryID: WorkspaceFileNode.ID?, tree: WorkspaceFileTree, rootAuthority: WorkspaceFileSystemRootAuthority
    ) throws -> WorkspaceCreationDirectory {
        guard let directoryID else {
            return WorkspaceCreationDirectory(relativePath: "", expectation: rootAuthority.directoryMutationExpectation)
        }
        guard let node = tree.node(id: directoryID), node.isDirectory else {
            throw WorkspaceMutationError.unavailableWorkspaceDirectory
        }
        if node.relativePath.isEmpty {
            return WorkspaceCreationDirectory(relativePath: "", expectation: rootAuthority.directoryMutationExpectation)
        }
        guard let expectation = node.mutationExpectation else { throw WorkspaceMutationError.unavailableWorkspaceDirectory }
        return WorkspaceCreationDirectory(relativePath: node.relativePath, expectation: expectation)
    }

    func validateWorkspaceMutationAvailability(_ source: WorkspaceFileSystemLocation) throws {
        try validateWorkspaceMutationRecoveryStoresLoaded(at: source.fileURL)
        guard !source.relativePath.isEmpty else { throw WorkspaceMutationError.workspaceRootIsImmutable }
        guard workspaceMutationNamespaceDepth == 0 else { throw WorkspaceMutationError.operationAlreadyInProgress }
        guard workspaceImageAssetInsertionCount == 0 else { throw WorkspaceMutationError.imageInsertionInProgress }
    }

    func workspaceMutationManagedSessions() -> [DocumentSession] {
        registry.sessions(from: [
            .windowDocuments, .warmCache, .retired, .editorBindings, .editorInstallations, .mutationRecovery,
        ])
    }

    func workspaceManagedSessionProof(
        for session: DocumentSession, rootAuthority: WorkspaceFileSystemRootAuthority
    ) -> WorkspaceManagedSessionProof? {
        let id = ObjectIdentifier(session)
        if let binding = anchoredSessionFileBindings[id], binding.location.rootAuthority == rootAuthority {
            return WorkspaceManagedSessionProof(
                location: binding.location, identity: binding.identity, sha256Digest: binding.sha256Digest
            )
        }
        if case let .proven(proof)? = unanchoredManagedSessionOwnershipProofs[id] {
            let loc = proof.installedWorkspaceLocation?.rootAuthority == rootAuthority
                ? proof.installedWorkspaceLocation
                : (proof.location.rootAuthority == rootAuthority ? proof.location : nil)
            if let loc {
                return WorkspaceManagedSessionProof(
                    location: loc, identity: proof.identity, sha256Digest: proof.sha256Digest
                )
            }
        }
        return nil
    }

    func workspaceSessionWithoutProof(
        _ session: DocumentSession, mayBeAffectedBy source: WorkspaceFileSystemLocation, sourceIsDirectory: Bool
    ) -> Bool {
        guard let stateURL = sessionStateURL(for: session),
              let rel = try? source.rootAuthority.relativePath(forFileURL: stateURL)
        else { return false }
        return exactRelativePath(rel, isAffectedBy: source.relativePath, sourceIsDirectory: sourceIsDirectory)
    }

    func validateWorkspaceRelocationDestinations(
        _ records: [WorkspaceSessionRelocationRecord], destination: WorkspaceFileSystemLocation
    ) throws {
        let relocatingIDs = Set(records.map { ObjectIdentifier($0.session) })
        try validateWorkspaceMutationDestinationOwnership(
            destination, excludingSessionIdentities: relocatingIDs, excludingSourceURLs: records.map(\.oldURL)
        )
        var destinationKeys = Set<[UInt8]>()
        for record in records {
            guard destinationKeys.insert(exactPathBytes(record.newURL)).inserted else {
                throw WorkspaceMutationError.sessionDestinationConflict(record.newURL)
            }
            for session in workspaceMutationManagedSessions() where !relocatingIDs.contains(ObjectIdentifier(session)) {
                if let url = sessionStateURL(for: session), exactFileURLSpellingMatches(url, record.newURL) {
                    throw WorkspaceMutationError.sessionDestinationConflict(record.newURL)
                }
            }
            if sessionPolicy.dirtyState(for: record.newURL) != nil {
                throw WorkspaceMutationError.sessionDestinationConflict(record.newURL)
            }
            try validateURLKeyDestination(record.newURL, records: records)
        }
    }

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
            {
                throw WorkspaceMutationError.sessionDestinationConflict(destination.fileURL)
            }
        }
        for ownedURL in workspaceMutationOwnedStateURLs() {
            if !excludingSourceURLs.contains(where: { exactFileURLSpellingMatches($0, ownedURL) }),
               let rel = try? destination.rootAuthority.relativePath(forFileURL: ownedURL),
               workspaceMutationDestination(destKey, owns: rel, parentIsCaseSensitive: caseSensitive)
            {
                throw WorkspaceMutationError.sessionDestinationConflict(destination.fileURL)
            }
        }
    }

    func workspaceMutationDestination(
        _ destinationKey: String, owns candidateRelativePath: String, parentIsCaseSensitive: Bool
    ) -> Bool {
        let candidateKey = workspaceSaveCopyAliasKey(candidateRelativePath, parentIsCaseSensitive: parentIsCaseSensitive)
        return workspaceMutationRelativePathIsAffected(candidateKey, source: destinationKey, sourceIsDirectory: true)
            || workspaceMutationRelativePathIsAffected(destinationKey, source: candidateKey, sourceIsDirectory: true)
    }

    func workspaceMutationOwnedStateURLs() -> [URL] {
        var urls = sessionPolicy.warmURLsInLeastRecentOrder
        urls.append(contentsOf: registry.warmSessionURLs)
        urls.append(contentsOf: retiredEditorDocumentSessions.keys)
        urls.append(contentsOf: lastKnownDiskHashes.keys)
        urls.append(contentsOf: lastKnownDiskModificationDates.keys)
        urls.append(contentsOf: pendingExternalTexts.keys)
        urls.append(contentsOf: pendingExternalFileVersions.keys)
        urls.append(contentsOf: deferredExternalChangeResolutions.keys)
        urls.append(contentsOf: externalResolutionIntentCaptures.keys)
        urls.append(contentsOf: detachedSessionURLs)
        urls.append(contentsOf: indeterminateSessionWriteContexts.values.map(\.location.fileURL))
        urls.append(contentsOf: workspaceMutationTextRecoveryContexts.values.map(\.originalURL))
        urls.append(contentsOf: pendingWorkspaceMutationTextRecoveryRecords.map(\.originalURL))
        urls.append(contentsOf: pendingWorkspaceMutationOperationRecoveryRecords.flatMap(\.workspaceOwnedCandidateDisplayURLs))
        urls.append(contentsOf: workspaceMutationOperationRecoveryRecords.values.flatMap(\.workspaceOwnedCandidateDisplayURLs))
        urls.append(contentsOf: workspaceMutationRecoveries.values.flatMap { $0.retainedCandidateLocations.map(\.fileURL) })
        if let prompt = externalChangePrompt { urls.append(prompt.fileURL) }
        if let prompt = missingFilePrompt { urls.append(prompt.fileURL) }
        return urls
    }

    func validateURLKeyDestination(_ destination: URL, records: [WorkspaceSessionRelocationRecord]) throws {
        guard !records.contains(where: { exactFileURLSpellingMatches($0.oldURL, destination) }) else {
            throw WorkspaceMutationError.sessionDestinationConflict(destination)
        }
        let buckets: [[URL]] = [
            Array(registry.warmSessionURLs), Array(retiredEditorDocumentSessions.keys),
            Array(lastKnownDiskHashes.keys), Array(lastKnownDiskModificationDates.keys),
            Array(pendingExternalTexts.keys), Array(pendingExternalFileVersions.keys),
            Array(deferredExternalChangeResolutions.keys), Array(externalResolutionIntentCaptures.keys),
            Array(detachedSessionURLs),
            [externalChangePrompt?.fileURL, missingFilePrompt?.fileURL].compactMap { $0 },
        ]
        if buckets.contains(where: { $0.contains(where: { exactFileURLSpellingMatches($0, destination) }) }) {
            throw WorkspaceMutationError.sessionDestinationConflict(destination)
        }
    }
}

func workspaceMutationRelativePathIsAffected(_ candidate: String, source: String, sourceIsDirectory: Bool) -> Bool {
    let c = candidate.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    let s = source.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    guard sourceIsDirectory ? c.count >= s.count : c.count == s.count else { return false }
    return zip(c, s).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
}

enum WorkspaceMutationError: LocalizedError {
    case invalidName, workspaceRootIsImmutable, operationAlreadyInProgress, imageInsertionInProgress
    case unavailableWorkspaceDirectory
    case itemOutsideWorkspace(URL), staleWorkspaceSnapshot(URL), unprovenSessionAuthority(URL)
    case indeterminateSession(URL), unsavedChanges(URL), sessionDestinationConflict(URL)
    case trashStagingCleanupRequired(URL), unexpectedDestination(URL)
    case operationFailed(WorkspaceItemMutationFailure, URL)
    case indeterminateOperation(URL, WorkspaceItemMutationFailure)

    var errorDescription: String? {
        switch self {
        case .invalidName: "The item name must be one filename without path traversal."
        case .workspaceRootIsImmutable: "The workspace root cannot be renamed, moved, or trashed from the sidebar."
        case let .itemOutsideWorkspace(url): "\(url.lastPathComponent) is outside the active workspace."
        case let .staleWorkspaceSnapshot(url): "\(url.lastPathComponent) changed after the workspace snapshot. Refresh and try again."
        case let .unprovenSessionAuthority(url): "The editor can no longer prove ownership of \(url.lastPathComponent)."
        case let .indeterminateSession(url): "\(url.lastPathComponent) already requires filesystem reconciliation."
        case let .unsavedChanges(url): "Save or discard changes in \(url.lastPathComponent) before moving it to Trash."
        case let .sessionDestinationConflict(url): "An editor session or pending editor state already owns \(url.lastPathComponent)."
        case .operationAlreadyInProgress: "Another workspace filesystem operation is still in progress."
        case .imageInsertionInProgress: "Wait for the current image insertion to finish before moving workspace items."
        case .unavailableWorkspaceDirectory: "The selected workspace folder is no longer available. Refresh and try again."
        case let .trashStagingCleanupRequired(url): "Plainsong could not remove its hidden staging folder \(url.lastPathComponent) from the workspace."
        case let .unexpectedDestination(url): "The file operation completed at an unexpected location: \(url.path)."
        case let .operationFailed(failure, url): "Could not move \(url.lastPathComponent): \(failure)."
        case let .indeterminateOperation(url, failure): "The final location of \(url.lastPathComponent) could not be proven (\(failure))."
        }
    }
}
