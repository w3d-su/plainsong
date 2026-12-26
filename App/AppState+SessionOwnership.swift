import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func releaseUnreferencedSessionOwnership(for session: DocumentSession) {
        removeRetainedRootScopeRegistrationIfUnreferenced(for: session)
        releaseRetainedWorkspaceAuthorityIfUnreferenced(for: session)
        let id = ObjectIdentifier(session)
        let record = registry.table[session: id]
        let releasable = switch record.unanchoredOwnershipProof {
        case .untitled?, .unavailable?: true
        default: false
        }
        guard releasable, !registry.contains(session, in: [
            .windowDocuments, .warmCache, .retired, .editorBindings, .editorInstallations, .mutationRecovery,
        ]),
            !registry.pendingEditorSourceInstallations.values.contains(where: { $0 === session }),
            record.mutationRecoveryID == nil, record.textRecoveryContext == nil,
            record.externalDiskInspectionTask == nil, record.externalReloadTask == nil,
            record.pendingExternalReloadApplication == nil, record.indeterminateWrite == nil,
            record.indeterminateWriteContext == nil, !record.hasIndeterminateMutation, !record.hasMutationWriteFence
        else { return }
        registry.table[session: id].unanchoredOwnershipProof = nil
        discardEditorImageAssetDocumentAuthority(for: session)
    }

    func retainUnanchoredManagedSessionOwnership(for session: DocumentSession) {
        let id = ObjectIdentifier(session)
        let record = registry.table[session: id]
        guard !record.hasIndeterminateMutation else { return }
        if record.anchoredFileBinding != nil { registry.table[session: id].unanchoredOwnershipProof = nil; return }
        guard record.indeterminateWriteContext == nil else {
            registry.table[session: id].unanchoredOwnershipProof = nil
            discardEditorImageAssetDocumentAuthority(for: session)
            return
        }
        if record.unanchoredOwnershipProof != nil { return }
        guard let fileURL = session.fileURL else {
            registry.table[session: id].unanchoredOwnershipProof = .untitled
            discardEditorImageAssetDocumentAuthority(for: session)
            return
        }
        do {
            let location = try WorkspaceFileSystemLocation(fileURL: fileURL)
            let read = try prepareEditorImageAssetDocumentRead(fileStore: registry.fileStore, at: location)
            retainUnanchoredManagedSessionOwnership(
                for: session, location: location, identity: read.result.metadata.identity,
                sha256Digest: read.result.sha256Digest, preparedImageAssetAuthority: read.preparedAuthority
            )
        } catch {
            registry.table[session: id].unanchoredOwnershipProof = .unavailable(fileURL: fileURL)
            discardEditorImageAssetDocumentAuthority(for: session)
        }
    }

    func retainUnanchoredManagedSessionOwnership(
        for session: DocumentSession, location: WorkspaceFileSystemLocation,
        identity: WorkspaceFileSystemIdentity, sha256Digest: String,
        preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority? = nil
    ) {
        let id = ObjectIdentifier(session)
        let record = registry.table[session: id]
        guard !record.hasIndeterminateMutation else { return }
        if record.anchoredFileBinding != nil { registry.table[session: id].unanchoredOwnershipProof = nil; return }
        guard record.indeterminateWriteContext == nil else {
            registry.table[session: id].unanchoredOwnershipProof = nil
            discardEditorImageAssetDocumentAuthority(for: session)
            return
        }
        if case let .proven(proof)? = record.unanchoredOwnershipProof {
            if proof.installedWorkspaceLocation == nil,
               let installed = installedWorkspaceLocation(for: proof.location.fileURL, identity: proof.identity)
            {
                registry.table[session: id].unanchoredOwnershipProof = .proven(UnanchoredManagedSessionFileProof(
                    location: proof.location, identity: proof.identity,
                    sha256Digest: proof.sha256Digest, installedWorkspaceLocation: installed
                ))
                installEditorImageAssetDocumentAuthority(
                    for: session, location: installed, identity: proof.identity,
                    preparedAuthority: nil, allowsBootstrapWithoutRetainedLineage: false
                )
            }
            return
        }
        guard record.unanchoredOwnershipProof == nil else { return }
        let installed = installedWorkspaceLocation(for: location.fileURL, identity: identity)
        registry.table[session: id].unanchoredOwnershipProof = .proven(UnanchoredManagedSessionFileProof(
            location: location, identity: identity, sha256Digest: sha256Digest, installedWorkspaceLocation: installed
        ))
        if let installed {
            installEditorImageAssetDocumentAuthority(
                for: session, location: installed, identity: identity,
                preparedAuthority: preparedImageAssetAuthority, allowsBootstrapWithoutRetainedLineage: true
            )
        } else {
            discardEditorImageAssetDocumentAuthority(for: session)
        }
    }

    func exactFileURLSpellingMatches(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.isFileURL && rhs.isFileURL
            && lhs.path(percentEncoded: false).utf8.elementsEqual(rhs.path(percentEncoded: false).utf8)
    }

    func observeRetainedFileVersion(for session: DocumentSession) throws -> ObservedRetainedFileVersion {
        let id = ObjectIdentifier(session)
        let record = registry.table[session: id]
        let location: WorkspaceFileSystemLocation
        if record.indeterminateWrite != nil, let ctx = record.indeterminateWriteContext {
            location = ctx.location
        } else if let binding = anchoredSessionFileBinding(for: session) {
            location = binding.location
        } else if case let .proven(proof)? = record.unanchoredOwnershipProof {
            location = proof.location
        } else if let ctx = record.indeterminateWriteContext {
            location = ctx.location
        } else {
            throw AppStateError.invalidSessionIdentity(sessionStateURL(for: session) ?? URL(fileURLWithPath: "/"))
        }
        let read = try prepareEditorImageAssetDocumentRead(fileStore: registry.fileStore, at: location)
        return ObservedRetainedFileVersion(
            location: location, result: read.result, preparedImageAssetAuthority: read.preparedAuthority
        )
    }

    func observedRetainedFileVersionDiffers(
        _ observation: ObservedRetainedFileVersion, for session: DocumentSession
    ) -> Bool {
        let record = registry.table[session: ObjectIdentifier(session)]
        if let binding = record.anchoredFileBinding {
            return binding.location != observation.location || binding.identity != observation.identity
                || binding.sha256Digest != observation.sha256Digest
        }
        if case let .proven(proof)? = record.unanchoredOwnershipProof {
            return proof.location != observation.location || proof.identity != observation.identity
                || proof.sha256Digest != observation.sha256Digest
        }
        return true
    }

    @discardableResult
    func reconcileObservedRetainedFileVersion(
        _ observation: ObservedRetainedFileVersion, for session: DocumentSession, canonicalURL: URL
    ) -> Bool {
        let id = ObjectIdentifier(session)
        let sessionRecord = registry.table[session: id]
        let urlRecord = registry.table[url: canonicalURL]
        let hasConflict = urlRecord.pendingExternalText != nil || urlRecord.pendingExternalFileVersion != nil
        let isDetached = urlRecord.isDetached
        let reattachesClean = isDetached && isUneditedSinceCleanDetach(session, at: canonicalURL)
        let changed = observedRetainedFileVersionDiffers(observation, for: session)
        guard !hasConflict, !isDetached || reattachesClean,
              sessionRecord.indeterminateWrite == nil, !sessionRecord.hasIndeterminateMutation,
              !changed || ((!session.isDirty || reattachesClean) && !hasPendingEditorSource(for: session))
        else { recordExternalChangeConflict(observation, for: session, canonicalURL: canonicalURL); return false }

        if changed || reattachesClean {
            session.reset(
                text: observation.file.text, url: canonicalURL, fileKind: observation.file.fileKind, isDirty: false
            )
            registry.setDetached(false, for: canonicalURL)
            registry.table[session: id].cleanDetachedRecord = nil
            for window in registry.connectedWindows where window.shownSession === session {
                window.missingFilePrompt = nil
            }
            if changed { notifyEditorFindExternalContentDidReplace(inWindowsShowing: session) }
        }
        recordKnownSessionDiskText(observation.file.text, for: session, canonicalURL: canonicalURL)
        return true
    }

    func recordExternalChangeConflict(
        _ observation: ObservedRetainedFileVersion, for session: DocumentSession, canonicalURL: URL
    ) {
        registry.setPendingExternalText(observation.file.text, for: canonicalURL)
        registry.setPendingExternalFileVersion(observation, for: canonicalURL)
        cancelAutosave(for: session)
        for window in registry.connectedWindows where window.shownSession === session {
            window.missingFilePrompt = nil
            window.externalChangePrompt = ExternalChangePrompt(fileURL: canonicalURL)
        }
    }

    func clearExternalChangeConflict(at canonicalURL: URL) {
        registry.setPendingExternalText(nil, for: canonicalURL)
        registry.setPendingExternalFileVersion(nil, for: canonicalURL)
    }

    @discardableResult
    func adoptObservedRetainedFileVersion(
        _ observation: ObservedRetainedFileVersion, for session: DocumentSession
    ) -> Bool {
        let id = ObjectIdentifier(session)
        let record = registry.table[session: id]
        guard !record.hasIndeterminateMutation else { return false }
        if let location = record.indeterminateWriteContext?.location ?? record.anchoredFileBinding?.location {
            guard location == observation.location else { return false }
            adoptAnchoredFileBinding(
                AnchoredWorkspaceSessionFileBinding(
                    location: location, identity: observation.identity, sha256Digest: observation.sha256Digest
                ),
                for: session, preparedImageAssetAuthority: observation.preparedImageAssetAuthority
            )
            return true
        }
        if case let .proven(proof)? = record.unanchoredOwnershipProof, proof.location == observation.location {
            let installed = proof.identity == observation.identity ? proof.installedWorkspaceLocation : nil
            registry.table[session: id].unanchoredOwnershipProof = .proven(UnanchoredManagedSessionFileProof(
                location: proof.location, identity: observation.identity,
                sha256Digest: observation.sha256Digest, installedWorkspaceLocation: installed
            ))
            if let installed {
                installEditorImageAssetDocumentAuthority(
                    for: session, location: installed, identity: observation.identity,
                    preparedAuthority: observation.preparedImageAssetAuthority,
                    allowsBootstrapWithoutRetainedLineage: false
                )
            } else {
                discardEditorImageAssetDocumentAuthority(for: session)
            }
            return true
        }
        return false
    }

    func adoptAnchoredFileBinding(
        _ binding: AnchoredWorkspaceSessionFileBinding, for session: DocumentSession,
        preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority? = nil,
        allowsImageAssetAuthorityBootstrap: Bool? = nil
    ) {
        let id = ObjectIdentifier(session)
        let record = registry.table[session: id]
        guard !record.hasIndeterminateMutation else { return }
        let hadRetained = record.anchoredFileBinding != nil || record.unanchoredOwnershipProof != nil
            || record.indeterminateWriteContext != nil
        registry.table[session: id].anchoredFileBinding = binding
        registry.table[session: id].unanchoredOwnershipProof = nil
        installEditorImageAssetDocumentAuthority(
            for: session, location: binding.location, identity: binding.identity,
            preparedAuthority: preparedImageAssetAuthority,
            allowsBootstrapWithoutRetainedLineage: allowsImageAssetAuthorityBootstrap ?? !hadRetained
        )
    }

    func handleUnanchoredExternalChange(for session: DocumentSession) {
        let record = registry.table[session: ObjectIdentifier(session)]
        guard record.indeterminateWrite == nil, !record.hasIndeterminateMutation else { return }
        guard case let .proven(proof)? = record.unanchoredOwnershipProof else {
            if let url = sessionStateURL(for: session),
               !FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
            {
                markSessionDetachedFromMissingFile(session, url: url)
            }
            return
        }
        let url = proof.location.fileURL
        do {
            let observation = try observeRetainedFileVersion(for: session)
            let changed = observedRetainedFileVersionDiffers(observation, for: session)
            guard reconcileObservedRetainedFileVersion(observation, for: session, canonicalURL: url) else { return }
            if changed, !adoptObservedRetainedFileVersion(observation, for: session) {
                recordExternalChangeConflict(observation, for: session, canonicalURL: url)
            }
        } catch WorkspaceAnchoredFileSystemError.missing {
            markSessionDetachedFromMissingFile(session, url: url)
        } catch {}
    }

    // MARK: - Save Copy & Export Inventory Ownership

    func validateWorkspaceSaveCopyDestinationOwnership(
        at location: WorkspaceFileSystemLocation, excluding sourceSession: DocumentSession
    ) throws -> WorkspaceNoFollowFileTargetInspection {
        let inspection = try WorkspaceNoFollowFileInspector.inspectFileTarget(at: location)
        guard inspection.canonicalLocation == location, !isWorkspaceMutationRecoveryCandidate(location) else {
            throw AppStateError.invalidSessionIdentity(location.fileURL)
        }
        let destID: WorkspaceFileSystemIdentity? = if case let .regular(id) = inspection.state { id } else { nil }
        try validateWorkspaceSaveCopyInventoryOwnership(
            destinationIdentity: destID, refusalURL: location.fileURL, excluding: sourceSession,
            isExactDestination: { $0 == location },
            overlapsDestination: {
                workspaceSaveCopyLocationsOverlap($0, location, parentIsCaseSensitive: inspection.parentIsCaseSensitive)
            }
        )
        return inspection
    }

    func validateWorkspaceSaveCopyInventoryOwnership(
        destinationIdentity: WorkspaceFileSystemIdentity?, refusalURL: URL,
        excluding sourceSession: DocumentSession?,
        isExactDestination: (WorkspaceFileSystemLocation) -> Bool,
        overlapsDestination: (WorkspaceFileSystemLocation) -> Bool
    ) throws {
        var inspected: Set<ObjectIdentifier> = []
        for candidate in workspaceSaveCopyOwnershipCandidates() {
            let id = ObjectIdentifier(candidate)
            guard inspected.insert(id).inserted else { continue }
            let record = registry.table[session: id]
            let binding = anchoredSessionFileBinding(for: candidate)
            let context = record.indeterminateWriteContext
            let proof: UnanchoredManagedSessionFileProof? =
                if binding == nil, context == nil {
                    switch record.unanchoredOwnershipProof {
                    case let .proven(value): value
                    case .untitled: nil
                    case .unavailable:
                        if candidate === sourceSession {
                            nil
                        } else {
                            throw AppStateError.invalidSessionIdentity(refusalURL)
                        }
                    case .none: throw AppStateError.invalidSessionIdentity(refusalURL)
                    }
                } else { nil }
            let retained = [binding?.location, context?.location].compactMap(\.self) + (proof?.retainedLocations ?? [])
            if candidate === sourceSession, destinationIdentity == nil, retained.contains(where: isExactDestination) {
                continue
            }
            let ownsByID = destinationIdentity.map { dest in
                binding?.identity == dest || record.indeterminateWrite?.preparedMetadata?.identity == dest
                    || proof?.identity == dest
            } == true
            if retained.contains(where: overlapsDestination) || ownsByID {
                throw AppStateError.invalidSessionIdentity(refusalURL)
            }
        }
    }

    func workspaceSaveCopyOwnershipCandidates() -> [DocumentSession] {
        registry.sessions(from: [
            .warmCache, .retired, .editorBindings, .editorInstallations, .mutationRecovery, .windowDocuments,
        ])
    }

    func workspaceSaveCopyLocationsMayAlias(
        _ lhs: WorkspaceFileSystemLocation, _ rhs: WorkspaceFileSystemLocation, parentIsCaseSensitive: Bool
    ) -> Bool {
        let lhsPath = lhs.rootAuthority == rhs.rootAuthority ? lhs.relativePath : lhs.fileURL
            .path(percentEncoded: false)
        let rhsPath = lhs.rootAuthority == rhs.rootAuthority ? rhs.relativePath : rhs.fileURL
            .path(percentEncoded: false)
        return workspaceSaveCopyAliasKey(lhsPath, parentIsCaseSensitive: parentIsCaseSensitive).utf8
            .elementsEqual(workspaceSaveCopyAliasKey(rhsPath, parentIsCaseSensitive: parentIsCaseSensitive).utf8)
    }

    func workspaceSaveCopyLocationsOverlap(
        _ lhs: WorkspaceFileSystemLocation, _ rhs: WorkspaceFileSystemLocation, parentIsCaseSensitive: Bool
    ) -> Bool {
        let lhsPath = lhs.rootAuthority == rhs.rootAuthority ? lhs.relativePath : lhs.fileURL
            .path(percentEncoded: false)
        let rhsPath = lhs.rootAuthority == rhs.rootAuthority ? rhs.relativePath : rhs.fileURL
            .path(percentEncoded: false)
        return workspaceSaveCopyPathsOverlap(lhsPath, rhsPath, parentIsCaseSensitive: parentIsCaseSensitive)
    }

    func workspaceSaveCopyPathsOverlap(_ lhsPath: String, _ rhsPath: String, parentIsCaseSensitive: Bool) -> Bool {
        let leftKey = workspaceSaveCopyAliasKey(lhsPath, parentIsCaseSensitive: parentIsCaseSensitive)
        let rightKey = workspaceSaveCopyAliasKey(rhsPath, parentIsCaseSensitive: parentIsCaseSensitive)
        return workspaceMutationRelativePathIsAffected(leftKey, source: rightKey, sourceIsDirectory: true)
            || workspaceMutationRelativePathIsAffected(rightKey, source: leftKey, sourceIsDirectory: true)
    }

    func workspaceSaveCopyAliasKey(_ relativePath: String, parentIsCaseSensitive: Bool) -> String {
        let nfc = relativePath.precomposedStringWithCanonicalMapping
        return parentIsCaseSensitive ? nfc : nfc
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    func workspaceSaveCopyFileURLsMayAlias(_ lhs: URL, _ rhs: URL, parentIsCaseSensitive: Bool) -> Bool {
        workspaceSaveCopyAliasKey(lhs.path(percentEncoded: false), parentIsCaseSensitive: parentIsCaseSensitive).utf8
            .elementsEqual(
                workspaceSaveCopyAliasKey(rhs.path(percentEncoded: false), parentIsCaseSensitive: parentIsCaseSensitive)
                    .utf8
            )
    }

    private func installedWorkspaceLocation(
        for fileURL: URL, identity: WorkspaceFileSystemIdentity
    ) -> WorkspaceFileSystemLocation? {
        guard let auth = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration,
              let loc = try? auth.canonicalizedLocation(forFileURL: fileURL),
              let insp = try? WorkspaceNoFollowFileInspector.inspectFileTarget(at: loc),
              insp.canonicalLocation == loc, case let .regular(fileID) = insp.state, fileID == identity
        else { return nil }
        return loc
    }
}
