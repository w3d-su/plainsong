import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

private struct ManagedSessionWriteContext {
    let location: WorkspaceFileSystemLocation
    let expectedIdentity: WorkspaceFileSystemIdentity
    let expectation: WorkspaceNoFollowFileWriteExpectation
}

extension AppState {
    /// `isSaving` is unpublished. A menu refresh during the write would see Save
    /// disabled, so the flag is cleared and the menu re-reads only after it returns.
    private func endSynchronousSave() {
        isSaving = false
        registry.noteMenuEnablementDidChange()
    }

    func save(session: DocumentSession, preparedAutosave: PreparedAutosave? = nil) throws {
        try validateWorkspaceMutationRecoveryStoresLoaded(
            at: sessionStateURL(for: session) ?? session.fileURL
        )
        guard session.fileURL != nil, let url = sessionStateURL(for: session) else { return }
        // Session refusals come before the write-authority lookup, in the order Save As and a
        // replacing close check them. A quarantined Save Copy and a recovery copy restored at
        // launch hold no authority, yet each must still report its own cause.
        let sessionIdentity = ObjectIdentifier(session)
        guard !workspaceMutationWriteFences.contains(sessionIdentity),
              !indeterminateWorkspaceMutationSessions.contains(sessionIdentity)
        else {
            throw AppStateError.workspaceMutationInProgress(url)
        }
        guard !hasPendingEditorSource(for: session) else {
            throw AppStateError.pendingEditorSource(url)
        }
        if let indeterminate = indeterminateSessionWrites[sessionIdentity] {
            let reconciliationURL = indeterminateSessionWriteContexts[sessionIdentity]?.location.fileURL
                ?? url
            throw MarkdownFileStoreError.writeRequiresReconciliation(reconciliationURL, indeterminate)
        }
        guard !isDetachedFromMissingFile(at: url) else {
            throw AppStateError.missingFile(url)
        }
        let writeContext = try managedSessionWriteContext(for: session, at: url)
        let promptWindows = registry.connectedWindows
        let hasMatchingExternalChangePrompt = promptWindows.contains {
            $0.externalChangePrompt.map { exactFileURLSpellingMatches($0.fileURL, url) } ?? false
        }
        guard pendingExternalTexts[url] == nil,
              pendingExternalFileVersions[url] == nil,
              !hasMatchingExternalChangePrompt,
              externalReloadTasks[sessionIdentity] == nil,
              pendingExternalReloadApplications[sessionIdentity] == nil,
              deferredExternalChangeResolutions[url] == nil,
              externalDiskInspectionTasks[sessionIdentity] == nil
        else {
            throw AppStateError.unresolvedExternalChange(url)
        }

        cancelAutosave(for: session)
        isSaving = true
        defer { endSynchronousSave() }

        let text = session.text
        if hasConflictingPhysicalSessionOwnership(
            writeContext.expectedIdentity,
            excluding: session
        ) {
            throw AppStateError.duplicateSessionOwnership(url)
        }
        let outcome = try performAnchoredFileSave(
            text: text,
            at: writeContext.location,
            expecting: writeContext.expectation,
            prepared: preparedAutosave?.content(for: session)
        )
        try finishSave(outcome, text: text, session: session, context: writeContext)
    }

    private func finishSave(
        _ outcome: WorkspaceFileWriteOutcome,
        text: String,
        session: DocumentSession,
        context writeContext: ManagedSessionWriteContext
    ) throws {
        let sessionIdentity = ObjectIdentifier(session)
        let destination = writeContext.location.fileURL
        let cleanupResult: WorkspaceDurableFileWrite?
        let textDigest: String
        switch outcome {
        case let .committedAndDurable(result):
            textDigest = result.sha256Digest ?? Self.contentHash(text)
            cleanupResult = result.cleanupState == .none ? nil : result
            indeterminateSessionWrites[sessionIdentity] = nil
            indeterminateSessionWriteContexts[sessionIdentity] = nil
            let preparedImageAssetAuthority =
                rebindEditorImageAssetDocumentAuthorityAfterSave(
                    for: session,
                    location: writeContext.location,
                    replacing: writeContext.expectedIdentity,
                    with: result.metadata.identity
                )
            adoptAnchoredFileBinding(
                AnchoredWorkspaceSessionFileBinding(
                    location: writeContext.location,
                    identity: result.metadata.identity,
                    sha256Digest: textDigest
                ),
                for: session,
                preparedImageAssetAuthority: preparedImageAssetAuthority
            )
        case let .notCommitted(result):
            handleExternalWritePreconditionFailure(result, for: session)
            throw notCommittedFileWriteError(result, destinationURL: destination)
        case let .committedButIndeterminate(result):
            indeterminateSessionWrites[sessionIdentity] = result
            indeterminateSessionWriteContexts[sessionIdentity] = IndeterminateSessionWriteContext(
                location: writeContext.location,
                preparedSHA256Digest: Self.contentHash(text)
            )
            cancelAutosave(for: session)
            refreshIndeterminateFileWriteReconciliation(for: session)
            throw MarkdownFileStoreError.writeRequiresReconciliation(destination, result)
        }
        // The write replaced the file, and the image inserter the editor holds works only for the
        // file it was made for. Saving an unchanged document publishes nothing else.
        if !session.isDirty {
            session.objectWillChange.send()
        }
        session.markSaved(text: text, url: destination)
        _ = clearWorkspaceMutationTextRecovery(for: session)
        sessionPolicy.updateDirtyState(for: destination, isDirty: false)
        detachedSessionURLs.remove(destination)
        lastKnownDiskHashes[destination] = textDigest
        lastKnownDiskModificationDates[destination] = nil
        if let cleanupResult {
            presentCommittedFileWriteCleanup(cleanupResult, destinationURL: destination)
        }
    }

    /// The write authority for `stateURL`, the session's state URL. Once `save(session:)` has
    /// refused an indeterminate write, that URL is the file the binding or proof names. A
    /// session with neither has no authority to write.
    private func managedSessionWriteContext(
        for session: DocumentSession,
        at stateURL: URL
    ) throws -> ManagedSessionWriteContext {
        let sessionIdentity = ObjectIdentifier(session)
        if let binding = anchoredSessionFileBinding(for: session) {
            return ManagedSessionWriteContext(
                location: binding.location,
                expectedIdentity: binding.identity,
                expectation: .existingContent(
                    binding.identity,
                    sha256Digest: binding.sha256Digest
                )
            )
        }
        if case let .proven(proof)? =
            unanchoredManagedSessionOwnershipProofs[sessionIdentity]
        {
            return ManagedSessionWriteContext(
                location: proof.location,
                expectedIdentity: proof.identity,
                expectation: .existingContent(
                    proof.identity,
                    sha256Digest: proof.sha256Digest
                )
            )
        }
        throw AppStateError.invalidSessionIdentity(stateURL)
    }

    /// Whether `url`'s document is detached from its missing file. The session may be shown
    /// by another window, whose missing-file prompt blocks this save too.
    private func isDetachedFromMissingFile(at url: URL) -> Bool {
        detachedSessionURLs.contains(url) || registry.connectedWindows.contains {
            $0.missingFilePrompt.map { exactFileURLSpellingMatches($0.fileURL, url) } ?? false
        }
    }

    func performAnchoredFileSave(
        text: String,
        at location: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceNoFollowFileWriteExpectation,
        prepared: WorkspacePreparedMarkdownSave? = nil
    ) throws -> WorkspaceFileWriteOutcome {
        if let anchoredFileSaveOverride {
            return try anchoredFileSaveOverride(text, location, expectation)
        }
        if let prepared {
            return try fileStore.save(prepared, at: location, expecting: expectation)
        }
        return try fileStore.save(text: text, at: location, expecting: expectation)
    }

    func notCommittedFileWriteError(
        _ result: WorkspaceNotCommittedFileWrite,
        destinationURL: URL
    ) -> MarkdownFileStoreError {
        if result.artifactState != .none {
            retainFileWriteArtifactNotice(
                destinationURL: destinationURL,
                destinationWasCommitted: false,
                artifactState: result.artifactState
            )
        }
        return .notCommitted(result, destinationURL: destinationURL)
    }

    /// A typed writer precondition can discover the same external B version before an FSEvent
    /// reaches `handleExternalChange`. Treat identity/content disagreement as the session-scoped
    /// arbitration event, not merely an unwritable save: one fresh retained-authority
    /// observation records the conflict and preserves A's proof.
    private func handleExternalWritePreconditionFailure(
        _ result: WorkspaceNotCommittedFileWrite,
        for session: DocumentSession
    ) {
        switch result.reason {
        case .changedIdentity, .changedContent:
            handleExternalChange(for: session)
        default:
            break
        }
    }

    func presentCommittedFileWriteCleanup(
        _ result: WorkspaceDurableFileWrite,
        destinationURL: URL
    ) {
        guard result.cleanupState != .none else { return }
        retainCommittedFileWriteCleanupNotice(
            result,
            destinationURL: destinationURL
        )
        present(
            MarkdownFileStoreError.committedWithCleanupRequired(destinationURL, result),
            title: "File Saved; Cleanup Required"
        )
    }

    func retainCommittedFileWriteCleanupNotice(
        _ result: WorkspaceDurableFileWrite,
        destinationURL: URL
    ) {
        guard result.cleanupState != .none else { return }
        retainFileWriteArtifactNotice(
            destinationURL: destinationURL,
            destinationWasCommitted: true,
            artifactState: result.cleanupState
        )
    }

    private func retainFileWriteArtifactNotice(
        destinationURL: URL,
        destinationWasCommitted: Bool,
        artifactState: WorkspaceFileWriteArtifactState
    ) {
        guard artifactState != .none else { return }
        let notice = FileWriteArtifactNotice(
            destinationURL: destinationURL.standardizedFileURL,
            destinationWasCommitted: destinationWasCommitted,
            artifactState: artifactState
        )
        guard !fileWriteArtifactNotices.contains(notice) else { return }
        fileWriteArtifactNotices.append(notice)
        KeyWindowRouter.shared.routeNotice(notice.id, owner: self)
    }

    /// Acknowledges one retained cleanup artifact without mutating the artifact itself. Removing
    /// the notice also releases the notice's exact filesystem authority when no other owner needs it.
    func acknowledgeFileWriteArtifactNotice(id: FileWriteArtifactNotice.ID) {
        fileWriteArtifactNotices.removeAll { $0.id == id }
        KeyWindowRouter.shared.forgetNotice(id)
    }

    func moveCurrentDocumentWorkToBackgroundBeforeSwitch() {
        moveCurrentAutosaveToBackground(for: shownSession)
    }
}
