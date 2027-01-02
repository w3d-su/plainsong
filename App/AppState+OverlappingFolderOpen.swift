import Foundation
import MarkdownCore
import WorkspaceKit

/// What two root authorities prove about the shown document's file.
enum OverlappingFolderDocumentProof {
    /// Both reach the same physical file at the same path. The location is under the new root.
    case sameFile(WorkspaceFileSystemLocation)
    /// Both reach the same path and find no file there.
    case missing
    case unproven
}

/// Opening the parent folder or a subfolder of the open one (§5). The shown document lies in
/// both, but its file proof names the outgoing folder's authority, and only that authority may
/// read or write for it. The document moves to the new authority when both prove the same file.
@MainActor
extension AppState {
    func proveDocument(
        _ session: DocumentSession,
        at outgoingLocation: WorkspaceFileSystemLocation,
        under rootAuthority: WorkspaceFileSystemRootAuthority
    ) async -> OverlappingFolderDocumentProof {
        let sessionIdentity = ObjectIdentifier(session)
        // An uncertain write belongs to the location it was started at.
        guard indeterminateSessionWrites[sessionIdentity] == nil,
              indeterminateSessionWriteContexts[sessionIdentity] == nil,
              !indeterminateWorkspaceMutationSessions.contains(sessionIdentity),
              let stateURL = sessionStateURL(for: session),
              exactFileURLSpellingMatches(stateURL, outgoingLocation.fileURL),
              let relativePath = try? rootAuthority.relativePath(forFileURL: outgoingLocation.fileURL),
              let location = try? rootAuthority.location(relativePath: relativePath),
              exactFileURLSpellingMatches(location.fileURL, outgoingLocation.fileURL)
        else { return .unproven }

        return await Task.detached(priority: .utility) { () -> OverlappingFolderDocumentProof in
            // Each inspection walks from its root's retained descriptor without following links,
            // and fails once another folder has taken the place of that root.
            guard let outgoing = try? WorkspaceNoFollowFileInspector.inspectFileTarget(at: outgoingLocation),
                  let incoming = try? WorkspaceNoFollowFileInspector.inspectFileTarget(at: location),
                  outgoing.canonicalLocation == outgoingLocation,
                  incoming.canonicalLocation == location,
                  outgoing.state == incoming.state
            else { return .unproven }
            return incoming.state == .missing ? .missing : .sameFile(location)
        }.value
    }

    /// Moves the shown document's file proof to `provenLocation` and prepares its activation
    /// there. The identity and digest of the version the document came from stay, so the
    /// activation still sees an outside change as one. A refused activation puts everything back.
    func prepareMovedShownDocumentActivation(
        _ file: PreparedWorkspaceReloadFile,
        provenLocation: WorkspaceFileSystemLocation
    ) throws -> PreparedAnchoredFileSessionActivation {
        let session = shownSession
        let sessionIdentity = ObjectIdentifier(session)
        let key = provenLocation.fileURL
        guard file.location == provenLocation, let outgoing = outgoingFileBinding(for: session) else {
            throw AppStateError.invalidSessionIdentity(key)
        }
        let previousBinding = anchoredSessionFileBindings[sessionIdentity]
        let previousProof = unanchoredManagedSessionOwnershipProofs[sessionIdentity]

        anchoredSessionFileBindings[sessionIdentity] = AnchoredWorkspaceSessionFileBinding(
            location: provenLocation,
            identity: outgoing.identity,
            sha256Digest: outgoing.sha256Digest
        )
        unanchoredManagedSessionOwnershipProofs[sessionIdentity] = nil
        // Closing the old folder took the document out of the warm cache. Without an editor it
        // is not retired either, and the activation would load a second session for the file.
        let becomesWarm = !isRetiredEditorSession(session) && !registry.isWarmSession(session)
        if becomesWarm {
            registry.setWarmSession(session, at: key)
        }

        let activation: PreparedAnchoredFileSessionActivation
        do {
            activation = try prepareAnchoredFileSessionActivation(file)
        } catch {
            anchoredSessionFileBindings[sessionIdentity] = previousBinding
            unanchoredManagedSessionOwnershipProofs[sessionIdentity] = previousProof
            if becomesWarm {
                registry.setWarmSession(nil, at: key)
            }
            throw error
        }

        // Image placement compares whole descriptor chains, and the two roots have different ones.
        if let prepared = file.preparedImageAssetAuthority,
           editorImageAssetDocumentAuthorities[sessionIdentity]?.matches(
               location: outgoing.location,
               identity: outgoing.identity
           ) == true
        {
            editorImageAssetDocumentAuthorities[sessionIdentity] =
                RetainedEditorImageAssetDocumentAuthority(prepared)
        }
        // A read started at the old location is refused when it ends, so start it again.
        if externalDiskInspectionTasks[sessionIdentity] != nil || deferredExternalChangeResolutions[key] != nil {
            handleExternalChange(for: session, advancingDiskEvent: false)
        }
        return activation
    }

    /// The file version the document holds under the outgoing root. A file opened by URL keeps
    /// it in an unanchored proof.
    private func outgoingFileBinding(for session: DocumentSession) -> AnchoredWorkspaceSessionFileBinding? {
        if let binding = anchoredSessionFileBinding(for: session) { return binding }
        guard case let .proven(proof)? = unanchoredManagedSessionOwnershipProofs[ObjectIdentifier(session)],
              let location = proof.installedWorkspaceLocation
        else { return nil }
        return AnchoredWorkspaceSessionFileBinding(
            location: location, identity: proof.identity, sha256Digest: proof.sha256Digest
        )
    }
}
