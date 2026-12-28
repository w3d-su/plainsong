import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func releaseUnreferencedSessionOwnership(for session: DocumentSession) {
        removeRetainedRootScopeRegistrationIfUnreferenced(for: session)
        releaseRetainedWorkspaceAuthorityIfUnreferenced(for: session)
        let rec = registry[session]
        let releasable = switch rec.unanchoredOwnershipProof {
        case .untitled?, .unavailable?: true
        default: false
        }
        guard releasable, !registry.contains(session, in: RegistrySessionSource.allManaged),
              !registry.pendingEditorSourceInstallations.values.contains(where: { $0 === session }),
              rec.mutationRecoveryID == nil, rec.textRecoveryContext == nil,
              rec.externalDiskInspectionTask == nil, rec.externalReloadTask == nil,
              rec.pendingExternalReloadApplication == nil, rec.indeterminateWrite == nil,
              rec.indeterminateWriteContext == nil, !rec.hasIndeterminateMutation, !rec.hasMutationWriteFence
        else { return }
        registry[session].unanchoredOwnershipProof = nil
        discardEditorImageAssetDocumentAuthority(for: session)
    }

    func retainUnanchoredManagedSessionOwnership(for session: DocumentSession) {
        let rec = registry[session]
        guard !rec.hasIndeterminateMutation else { return }
        if rec.anchoredFileBinding != nil { registry[session].unanchoredOwnershipProof = nil; return }
        guard rec.indeterminateWriteContext == nil else {
            registry[session].unanchoredOwnershipProof = nil
            discardEditorImageAssetDocumentAuthority(for: session); return
        }
        guard rec.unanchoredOwnershipProof == nil else { return }
        guard let fileURL = session.fileURL else {
            registry[session].unanchoredOwnershipProof = .untitled
            discardEditorImageAssetDocumentAuthority(for: session); return
        }
        do {
            let loc = try FSLocation(fileURL: fileURL)
            let read = try prepareEditorImageAssetDocumentRead(fileStore: registry.fileStore, at: loc)
            retainUnanchoredManagedSessionOwnership(
                for: session, location: loc, identity: read.result.metadata.identity,
                sha256Digest: read.result.sha256Digest, preparedImageAssetAuthority: read.preparedAuthority
            )
        } catch {
            registry[session].unanchoredOwnershipProof = .unavailable(fileURL: fileURL)
            discardEditorImageAssetDocumentAuthority(for: session)
        }
    }

    func retainUnanchoredManagedSessionOwnership(
        for session: DocumentSession, location: FSLocation, identity: WorkspaceFileSystemIdentity,
        sha256Digest: String, preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority? = nil
    ) {
        let rec = registry[session]
        guard !rec.hasIndeterminateMutation else { return }
        if rec.anchoredFileBinding != nil { registry[session].unanchoredOwnershipProof = nil; return }
        guard rec.indeterminateWriteContext == nil else {
            registry[session].unanchoredOwnershipProof = nil
            discardEditorImageAssetDocumentAuthority(for: session); return
        }
        if case let .proven(proof)? = rec.unanchoredOwnershipProof {
            if proof.installedWorkspaceLocation == nil,
               let installed = installedWorkspaceLocation(for: proof.location.fileURL, identity: proof.identity)
            {
                registry[session].unanchoredOwnershipProof = .proven(.init(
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
        guard rec.unanchoredOwnershipProof == nil else { return }
        let installed = installedWorkspaceLocation(for: location.fileURL, identity: identity)
        registry[session].unanchoredOwnershipProof = .proven(.init(
            location: location, identity: identity, sha256Digest: sha256Digest, installedWorkspaceLocation: installed
        ))
        if let installed {
            installEditorImageAssetDocumentAuthority(
                for: session, location: installed, identity: identity,
                preparedAuthority: preparedImageAssetAuthority, allowsBootstrapWithoutRetainedLineage: true
            )
        } else { discardEditorImageAssetDocumentAuthority(for: session) }
    }

    func exactFileURLSpellingMatches(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.matchesPath(rhs)
    }

    func observeRetainedFileVersion(for session: DocumentSession) throws -> ObservedRetainedFileVersion {
        let rec = registry[session]; let location: FSLocation
        if rec.indeterminateWrite != nil, let ctx = rec.indeterminateWriteContext {
            location = ctx.location
        } else if let binding = anchoredSessionFileBinding(for: session) {
            location = binding.location
        } else if case let .proven(proof)? = rec.unanchoredOwnershipProof {
            location = proof.location
        } else if let ctx = rec.indeterminateWriteContext {
            location = ctx.location
        } else {
            throw AppStateError.invalidSessionIdentity(sessionStateURL(for: session) ?? URL(fileURLWithPath: "/"))
        }
        let read = try prepareEditorImageAssetDocumentRead(fileStore: registry.fileStore, at: location)
        return .init(location: location, result: read.result, preparedImageAssetAuthority: read.preparedAuthority)
    }

    func observedRetainedFileVersionDiffers(_ obs: ObservedRetainedFileVersion, for session: DocumentSession) -> Bool {
        let rec = registry[session]
        if let binding = rec.anchoredFileBinding {
            return binding.location != obs.location || binding.identity != obs.identity || binding.sha256Digest != obs
                .sha256Digest
        }
        if case let .proven(proof)? = rec.unanchoredOwnershipProof {
            return proof.location != obs.location || proof.identity != obs.identity || proof.sha256Digest != obs
                .sha256Digest
        }
        return true
    }

    @discardableResult
    func reconcileObservedRetainedFileVersion(
        _ obs: ObservedRetainedFileVersion, for session: DocumentSession, canonicalURL: URL
    ) -> Bool {
        let (rec, urlRec) = (registry[session], registry[canonicalURL])
        let hasConflict = urlRec.pendingExternalText != nil || urlRec.pendingExternalFileVersion != nil
        let isDetached = urlRec.isDetached
        let reattachesClean = isDetached && isUneditedSinceCleanDetach(session, at: canonicalURL)
        let changed = observedRetainedFileVersionDiffers(obs, for: session)
        guard !hasConflict, !isDetached || reattachesClean,
              rec.indeterminateWrite == nil, !rec.hasIndeterminateMutation,
              !changed || ((!session.isDirty || reattachesClean) && !hasPendingEditorSource(for: session))
        else { recordExternalChangeConflict(obs, for: session, canonicalURL: canonicalURL); return false }
        if changed || reattachesClean {
            session.reset(text: obs.file.text, url: canonicalURL, fileKind: obs.file.fileKind, isDirty: false)
            registry.setDetached(false, for: canonicalURL); registry[session].cleanDetachedRecord = nil
            for win in registry.connectedWindows where win.shownSession === session {
                win.missingFilePrompt = nil
            }
            if changed { notifyEditorFindExternalContentDidReplace(inWindowsShowing: session) }
        }
        recordKnownSessionDiskText(obs.file.text, for: session, canonicalURL: canonicalURL); return true
    }

    func recordExternalChangeConflict(
        _ obs: ObservedRetainedFileVersion, for session: DocumentSession, canonicalURL: URL
    ) {
        registry.setPendingExternalText(obs.file.text, for: canonicalURL)
        registry.setPendingExternalFileVersion(obs, for: canonicalURL)
        cancelAutosave(for: session)
        for win in registry.connectedWindows where win.shownSession === session {
            win.missingFilePrompt = nil; win.externalChangePrompt = .init(fileURL: canonicalURL)
        }
    }

    func clearExternalChangeConflict(at canonicalURL: URL) {
        registry.setPendingExternalText(nil, for: canonicalURL)
        registry.setPendingExternalFileVersion(nil, for: canonicalURL)
    }

    @discardableResult
    func adoptObservedRetainedFileVersion(_ obs: ObservedRetainedFileVersion, for session: DocumentSession) -> Bool {
        let rec = registry[session]; guard !rec.hasIndeterminateMutation else { return false }
        if let loc = rec.indeterminateWriteContext?.location ?? rec.anchoredFileBinding?.location {
            guard loc == obs.location else { return false }
            adoptAnchoredFileBinding(
                .init(location: loc, identity: obs.identity, sha256Digest: obs.sha256Digest),
                for: session, preparedImageAssetAuthority: obs.preparedImageAssetAuthority
            )
            return true
        }
        if case let .proven(proof)? = rec.unanchoredOwnershipProof, proof.location == obs.location {
            let installed = proof.identity == obs.identity ? proof.installedWorkspaceLocation : nil
            registry[session].unanchoredOwnershipProof = .proven(.init(
                location: proof.location, identity: obs.identity,
                sha256Digest: obs.sha256Digest, installedWorkspaceLocation: installed
            ))
            if let installed {
                installEditorImageAssetDocumentAuthority(
                    for: session, location: installed, identity: obs.identity,
                    preparedAuthority: obs.preparedImageAssetAuthority, allowsBootstrapWithoutRetainedLineage: false
                )
            } else { discardEditorImageAssetDocumentAuthority(for: session) }
            return true
        }
        return false
    }

    func adoptAnchoredFileBinding(
        _ binding: AnchoredWorkspaceSessionFileBinding, for session: DocumentSession,
        preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority? = nil,
        allowsImageAssetAuthorityBootstrap: Bool? = nil
    ) {
        let rec = registry[session]; guard !rec.hasIndeterminateMutation else { return }
        let hadRetained = rec.anchoredFileBinding != nil || rec.unanchoredOwnershipProof != nil
            || rec.indeterminateWriteContext != nil
        registry[session].anchoredFileBinding = binding; registry[session].unanchoredOwnershipProof = nil
        installEditorImageAssetDocumentAuthority(
            for: session, location: binding.location, identity: binding.identity,
            preparedAuthority: preparedImageAssetAuthority,
            allowsBootstrapWithoutRetainedLineage: allowsImageAssetAuthorityBootstrap ?? !hadRetained
        )
    }

    func handleUnanchoredExternalChange(for session: DocumentSession) {
        let rec = registry[session]
        guard rec.indeterminateWrite == nil, !rec.hasIndeterminateMutation else { return }
        guard case let .proven(proof)? = rec.unanchoredOwnershipProof else {
            if let url = sessionStateURL(for: session),
               !FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
            {
                markSessionDetachedFromMissingFile(session, url: url)
            }
            return
        }
        reconcileDirectExternalObservation(for: session, url: proof.location.fileURL)
    }

    func reconcileDirectExternalObservation(for session: DocumentSession, url: URL) {
        do {
            let obs = try observeRetainedFileVersion(for: session)
            let changed = observedRetainedFileVersionDiffers(obs, for: session)
            guard reconcileObservedRetainedFileVersion(obs, for: session, canonicalURL: url) else { return }
            if changed, !adoptObservedRetainedFileVersion(obs, for: session) {
                recordExternalChangeConflict(obs, for: session, canonicalURL: url)
            }
        } catch WorkspaceAnchoredFileSystemError.missing {
            markSessionDetachedFromMissingFile(session, url: url)
        } catch {}
    }

    // MARK: - Save Copy & Export Inventory Ownership

    func validateWorkspaceSaveCopyDestinationOwnership(
        at location: FSLocation, excluding sourceSession: DocumentSession
    ) throws -> WorkspaceNoFollowFileTargetInspection {
        let insp = try WorkspaceNoFollowFileInspector.inspectFileTarget(at: location)
        guard insp.canonicalLocation == location, !isWorkspaceMutationRecoveryCandidate(location) else {
            throw AppStateError.invalidSessionIdentity(location.fileURL)
        }
        let destID: WorkspaceFileSystemIdentity? = if case let .regular(id) = insp.state { id } else { nil }
        try validateWorkspaceSaveCopyInventoryOwnership(
            destinationIdentity: destID, refusalURL: location.fileURL, excluding: sourceSession,
            isExactDestination: { $0 == location },
            overlapsDestination: { workspaceSaveCopyLocationsOverlap(
                $0,
                location,
                parentIsCaseSensitive: insp.parentIsCaseSensitive
            ) }
        )
        return insp
    }

    func validateWorkspaceSaveCopyInventoryOwnership(
        destinationIdentity: WorkspaceFileSystemIdentity?, refusalURL: URL, excluding sourceSession: DocumentSession?,
        isExactDestination: (FSLocation) -> Bool, overlapsDestination: (FSLocation) -> Bool
    ) throws {
        var inspected: Set<ObjectIdentifier> = []
        for cand in workspaceSaveCopyOwnershipCandidates() where inspected.insert(ObjectIdentifier(cand)).inserted {
            let rec = registry[cand]; let binding = anchoredSessionFileBinding(for: cand); let ctx = rec
                .indeterminateWriteContext
            let proof: UnanchoredManagedSessionFileProof?
            if binding == nil, ctx == nil {
                switch rec.unanchoredOwnershipProof {
                case let .proven(val): proof = val
                case .untitled: proof = nil
                case .unavailable:
                    if cand === sourceSession {
                        proof = nil
                    } else {
                        throw AppStateError.invalidSessionIdentity(refusalURL)
                    }
                case .none: throw AppStateError.invalidSessionIdentity(refusalURL)
                }
            } else { proof = nil }
            let retained = [binding?.location, ctx?.location].compactMap(\.self) + (proof?.retainedLocations ?? [])
            if cand === sourceSession, destinationIdentity == nil,
               retained.contains(where: isExactDestination) { continue }
            let ownsByID = destinationIdentity.map { dest in
                binding?.identity == dest || rec.indeterminateWrite?.preparedMetadata?.identity == dest || proof?
                    .identity == dest
            } == true
            if retained.contains(where: overlapsDestination) || ownsByID {
                throw AppStateError.invalidSessionIdentity(refusalURL)
            }
        }
    }

    func workspaceSaveCopyOwnershipCandidates() -> [DocumentSession] {
        registry.sessions(from: [
            .warmCache,
            .retired,
            .editorBindings,
            .editorInstallations,
            .mutationRecovery,
            .windowDocuments,
        ])
    }

    private func saveCopyPathPair(_ lhs: FSLocation, _ rhs: FSLocation) -> (String, String) {
        lhs.rootAuthority == rhs.rootAuthority
            ? (lhs.relativePath, rhs.relativePath)
            : (lhs.fileURL.path(percentEncoded: false), rhs.fileURL.path(percentEncoded: false))
    }

    func workspaceSaveCopyLocationsMayAlias(_ lhs: FSLocation, _ rhs: FSLocation, parentIsCaseSensitive: Bool) -> Bool {
        let (left, right) = saveCopyPathPair(lhs, rhs)
        return workspaceSaveCopyAliasKey(left, parentIsCaseSensitive: parentIsCaseSensitive).utf8
            .elementsEqual(workspaceSaveCopyAliasKey(right, parentIsCaseSensitive: parentIsCaseSensitive).utf8)
    }

    func workspaceSaveCopyLocationsOverlap(_ lhs: FSLocation, _ rhs: FSLocation, parentIsCaseSensitive: Bool) -> Bool {
        let (left, right) = saveCopyPathPair(lhs, rhs)
        return workspaceSaveCopyPathsOverlap(left, right, parentIsCaseSensitive: parentIsCaseSensitive)
    }

    func workspaceSaveCopyPathsOverlap(_ lhsPath: String, _ rhsPath: String, parentIsCaseSensitive: Bool) -> Bool {
        let leftKey = workspaceSaveCopyAliasKey(lhsPath, parentIsCaseSensitive: parentIsCaseSensitive)
        let rightKey = workspaceSaveCopyAliasKey(rhsPath, parentIsCaseSensitive: parentIsCaseSensitive)
        return workspaceMutationRelativePathIsAffected(leftKey, source: rightKey, sourceIsDirectory: true)
            || workspaceMutationRelativePathIsAffected(rightKey, source: leftKey, sourceIsDirectory: true)
    }

    func workspaceSaveCopyAliasKey(_ relativePath: String, parentIsCaseSensitive: Bool) -> String {
        let nfc = relativePath.precomposedStringWithCanonicalMapping
        return parentIsCaseSensitive ? nfc
            : nfc.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    func workspaceSaveCopyFileURLsMayAlias(_ lhs: URL, _ rhs: URL, parentIsCaseSensitive: Bool) -> Bool {
        workspaceSaveCopyAliasKey(lhs.path(percentEncoded: false), parentIsCaseSensitive: parentIsCaseSensitive).utf8
            .elementsEqual(workspaceSaveCopyAliasKey(
                rhs.path(percentEncoded: false),
                parentIsCaseSensitive: parentIsCaseSensitive
            ).utf8)
    }

    private func installedWorkspaceLocation(for fileURL: URL, identity: WorkspaceFileSystemIdentity) -> FSLocation? {
        guard let auth = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration,
              let loc = try? auth.canonicalizedLocation(forFileURL: fileURL),
              let insp = try? WorkspaceNoFollowFileInspector.inspectFileTarget(at: loc),
              insp.canonicalLocation == loc, case let .regular(fileID) = insp.state, fileID == identity
        else { return nil }
        return loc
    }
}
