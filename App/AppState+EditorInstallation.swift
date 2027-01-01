import EditorKit
import Foundation
import MarkdownCore
import SwiftUI

@MainActor
extension AppState {
    func installEditorDocumentBinding(
        _ installation: EditorDocumentBindingInstallation, session: DocumentSession,
        expectedBindingID: EditorDocumentBindingID
    ) {
        guard installation.bindingID == expectedBindingID,
              isRegisteredEditorDocumentBinding(expectedBindingID, session: session),
              isManagedEditorSession(session) || retirementOwnsBinding(expectedBindingID, session: session)
        else { return }
        if let existing = registry.editorBindingInstallations[installation] {
            if existing !== session { assertionFailure("One exact editor installation cannot own two sessions") }
            return
        }
        editorInstallationWindows[installation] = RegisteredWindowState(window: windowState)
        registry.editorBindingInstallations[installation] = session
        let id = ObjectIdentifier(session)
        if shownSession === session {
            transferEditorWriterForAdoption(of: session)
        } else if registry.isShownByAnyWindow(session) {
            supersededEditorWriterInstallations.insert(installation)
        }
        if registry.table[session: id].writerInstallation == nil,
           !supersededEditorWriterInstallations.contains(installation)
        {
            registry.table[session: id].writerInstallation = installation
        }
        assertSingleCrossWindowEditorInstallation(for: session)
        if let url = retiredCanonicalURL(for: session), var retirement = registry.table[url: url].retiredSession {
            retirement.bindingIDs.insert(expectedBindingID)
            retirement.awaitingInstallations.insert(installation)
            registry.table[url: url].retiredSession = retirement
        }
        reconcileSessionPolicyAfterEditorLeaseChange()
    }

    func revokeEditorDocumentBinding(
        _ installation: EditorDocumentBindingInstallation, session: DocumentSession,
        expectedBindingID: EditorDocumentBindingID
    ) {
        guard installation.bindingID == expectedBindingID,
              registry.editorBindingInstallations[installation] === session else { return }
        let id = ObjectIdentifier(session)
        let endedPending = registry.pendingEditorSourceInstallations.removeValue(forKey: installation) === session
        if registry.table[session: id]
            .writerInstallation == installation { registry.table[session: id].writerInstallation = nil }
        registry.editorDocumentSourceSynchronizers[installation] = nil
        registry.editorBindingInstallations[installation] = nil
        editorInstallationWindows[installation] = nil
        supersededEditorWriterInstallations.remove(installation)
        restoreShownWriterIfUnowned(session)
        let retiredCold = retiredCanonicalURL(for: session).map { !registry.isWarmSession(session, at: $0) } ?? false
        let holdsScope = !registry.table[session: id].retainedAuthorityOwners.isEmpty
        if !isEditorDocumentBindingInstalled(expectedBindingID, session: session),
           retiredCold || (holdsScope && !registry.isWarmSession(session)
               && (isRetiredEditorSession(session) || !registry.isShownByAnyWindow(session)))
        {
            removeEditorDocumentBindingRegistration(for: session, bindingID: expectedBindingID)
        }
        if let url = retiredCanonicalURL(for: session), var retirement = registry.table[url: url].retiredSession {
            retirement.awaitingInstallations.remove(installation)
            registry.table[url: url].retiredSession = retirement
        }
        reconcileSessionPolicyAfterEditorLeaseChange()
        synchronizePendingExternalReloadIfPossible(for: session)
        finishRetiredEditorDocumentSessionIfPossible(for: session)
        releaseRetainedWorkspaceAuthorityIfUnreferenced(for: session)
        if endedPending {
            resolveDeferredExternalChangeIfPossible(for: session)
            if session.isDirty, canAutosave(session: session) { scheduleAutosave(for: session) }
        }
    }

    /// Undo and Redo take the writer only when they edit the text. Menu lookup must
    /// neither take it from another window nor reactivate a released one.
    func previewUndoWriter(for session: DocumentSession) -> EditorDocumentBindingInstallation? {
        guard shownSession === session,
              let writer = registry.table[session: ObjectIdentifier(session)].writerInstallation,
              editorInstallationWindows[writer]?.window === windowState,
              !supersededEditorWriterInstallations.contains(writer),
              isAuthorizedEditorDocumentBinding(writer, session: session),
              !isExternalSourceMutationFenced(for: session)
        else { return nil }
        return writer
    }

    func activateEditorDocumentWriter(
        _ installation: EditorDocumentBindingInstallation, baseSnapshot: EditorDocumentSourceSnapshot,
        session: DocumentSession, expectedBindingID: EditorDocumentBindingID
    ) -> EditorDocumentWriterEventResult {
        let current = EditorDocumentSourceSnapshot(source: session.text, revision: session.version)
        guard installation.bindingID == expectedBindingID,
              !supersededEditorWriterInstallations.contains(installation),
              isAuthorizedEditorDocumentBinding(installation, session: session),
              !isExternalSourceMutationFenced(for: session)
              || canPublishEditorSourceDuringExternalResolution(installation, session: session)
        else { return .rejected(current) }

        let id = ObjectIdentifier(session)
        guard baseSnapshot.revision == current.revision else {
            if registry.table[session: id].writerInstallation == installation,
               registry.pendingEditorSourceInstallations[installation] == nil
            {
                registry.table[session: id].writerInstallation = nil
            }
            return .synchronize(current)
        }
        if let prev = registry.table[session: id].writerInstallation, prev != installation,
           registry.pendingEditorSourceInstallations[prev] === session
        {
            return .rejected(current)
        }
        registry.table[session: id].writerInstallation = installation
        assertSingleCrossWindowEditorInstallation(for: session)
        return .activated(current)
    }

    func releaseEditorDocumentWriter(
        _ installation: EditorDocumentBindingInstallation, session: DocumentSession,
        expectedBindingID: EditorDocumentBindingID
    ) -> Bool {
        guard installation.bindingID == expectedBindingID else { return false }
        let id = ObjectIdentifier(session)
        guard registry.table[session: id].writerInstallation == installation,
              registry.pendingEditorSourceInstallations[installation] == nil
        else {
            return false
        }
        registry.table[session: id].writerInstallation = nil
        return true
    }

    func beginEditorPendingSource(
        _ installation: EditorDocumentBindingInstallation, session: DocumentSession,
        expectedBindingID: EditorDocumentBindingID
    ) {
        guard installation.bindingID == expectedBindingID,
              isAuthorizedEditorDocumentBinding(installation, session: session),
              registry.table[session: ObjectIdentifier(session)].writerInstallation == installation
        else { return }
        if let existing = registry.pendingEditorSourceInstallations[installation] {
            if existing !== session { assertionFailure("One exact editor installation cannot defer two sessions") }
            return
        }
        registry.pendingEditorSourceInstallations[installation] = session
        cancelAutosave(for: session)
    }

    func endEditorPendingSource(
        _ installation: EditorDocumentBindingInstallation, session: DocumentSession,
        expectedBindingID: EditorDocumentBindingID
    ) {
        guard installation.bindingID == expectedBindingID,
              registry.pendingEditorSourceInstallations[installation] === session else { return }
        registry.pendingEditorSourceInstallations[installation] = nil
        resolveDeferredExternalChangeIfPossible(for: session)
        if session.isDirty, canAutosave(session: session) { scheduleAutosave(for: session) }
    }

    func isAuthorizedEditorDocumentBinding(_ installation: EditorDocumentBindingInstallation,
                                           session: DocumentSession) -> Bool
    {
        registry.editorBindingInstallations[installation] === session
            && isRegisteredEditorDocumentBinding(installation.bindingID, session: session)
            && (isManagedEditorSession(session) || retirementOwnsBinding(installation.bindingID, session: session))
    }

    func registeredEditorDocumentBindingID(for session: DocumentSession) -> EditorDocumentBindingID? {
        let id = ObjectIdentifier(session)
        guard let bindingID = registry.table[session: id].bindingID else { return nil }
        guard registry.editorDocumentBindingSessions[bindingID] === session else {
            if registry.editorDocumentBindingSessions[bindingID] == nil { registry.table[session: id].bindingID = nil }
            return nil
        }
        return bindingID
    }

    func isRegisteredEditorDocumentBinding(_ bindingID: EditorDocumentBindingID, session: DocumentSession) -> Bool {
        registeredEditorDocumentBindingID(for: session) == bindingID
    }

    func retirementOwnsBinding(_ bindingID: EditorDocumentBindingID, session: DocumentSession) -> Bool {
        registry.table.urls.values.contains {
            $0.retiredSession?.session === session && $0.retiredSession?.bindingIDs.contains(bindingID) == true
        }
    }

    func retiredCanonicalURL(for session: DocumentSession) -> URL? {
        let matches = registry.table.urls.compactMap { $0.value.retiredSession?.session === session ? $0.key : nil }
        guard matches.count <= 1
        else {
            assertionFailure("One session cannot have multiple retirement identities")
            return nil
        }
        return matches.first
    }

    func finishRetiredEditorDocumentSessionIfPossible(_ canonicalURL: URL) {
        guard let retirement = registry.table[url: canonicalURL].retiredSession,
              retirement.awaitingInstallations.isEmpty else { return }
        let session = retirement.session
        let id = ObjectIdentifier(session)
        if registry.table[session: id].externalDiskInspectionTask != nil || registry.table[session: id]
            .externalReloadTask != nil
            || registry.table[session: id].pendingExternalReloadApplication != nil || registry.table[url: canonicalURL]
            .deferredExternalResolution != nil
            || registry.table[session: id].indeterminateWrite != nil || registry.table[session: id]
            .hasIndeterminateMutation
            || registry.table[session: id].hasMutationWriteFence
        {
            cancelAutosave(for: session)
            return
        }
        if registry.table[url: canonicalURL].pendingExternalText != nil || registry.table[url: canonicalURL]
            .pendingExternalFileVersion != nil
            || registry.table[url: canonicalURL].isDetached
        {
            cancelAutosave(for: session)
            restoreRecoveryPrompt(for: session)
            return
        }
        if session.isDirty {
            do { try save(session: session) } catch {
                restoreRecoveryPrompt(for: session)
                present(
                    error,
                    title: "Could Not Save Retired File"
                )
                return
            }
        }
        registry.table[url: canonicalURL].retiredSession = nil
        for owner in retirement.securityScopedAuthorityOwners {
            owner.release(session)
        }
        if liveEditorDocumentBindingInstallations(for: session).isEmpty || !isManagedEditorSession(session) {
            if !isManagedEditorSession(session) { cancelAutosave(for: session) }
            removeEditorDocumentBindingRegistration(for: session)
        }
        clearRetiredSessionMetadataIfUnreferenced(for: canonicalURL, session: session)
    }

    func clearRetiredSessionMetadataIfUnreferenced(for canonicalURL: URL, session: DocumentSession) {
        let id = ObjectIdentifier(session)
        guard registry.table[session: id].indeterminateWrite == nil,
              !registry.table[session: id].hasIndeterminateMutation,
              !registry.table[session: id].hasMutationWriteFence, !registry.isShownByAnyWindow(session),
              !registry.isWarmSession(session, at: canonicalURL),
              !registry.table.urls.values.contains(where: { $0.retiredSession?.session === session })
        else { return }
        registry.table[url: canonicalURL].lastKnownDiskHash = nil
        registry.table[url: canonicalURL].lastKnownDiskModificationDate = nil
        clearExternalChangeConflict(at: canonicalURL)
        registry.setDeferredExternalResolution(nil, for: canonicalURL)
        registry.table[url: canonicalURL].externalResolutionIntentCapture = nil
        registry.setDetached(false, for: canonicalURL)
        registry.cancelExternalReloadTask(for: id)
        registry.cancelExternalDiskInspectionTask(for: id)
        registry.setPendingExternalReloadApplication(nil, for: id)
        registry.table[session: id].anchoredFileBinding = nil
        registry.table[session: id].unanchoredOwnershipProof = nil
        discardEditorImageAssetDocumentAuthority(for: session)
        registry.setIndeterminateWrite(nil, for: id)
        registry.table[session: id].indeterminateWriteContext = nil
        registry.setIndeterminateMutation(false, for: id)
    }
}
