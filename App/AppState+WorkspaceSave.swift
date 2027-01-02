import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

private struct ManagedSessionWriteContext {
    let location: WorkspaceFileSystemLocation
    let expectedIdentity: WorkspaceFileSystemIdentity
    let expectation: WorkspaceNoFollowFileWriteExpectation
}

@MainActor
struct PreparedAutosave {
    private let sessionIdentity: ObjectIdentifier
    private let version: Int
    private let content: WorkspacePreparedMarkdownSave

    static func prepare(for session: DocumentSession) async -> Self? {
        let text = session.text
        guard session.isDirty, text.utf8.count >= 512 * 1024 else { return nil }
        let saved = session.savedText
        let version = session.version
        let content = await Task.detached(priority: .utility) {
            WorkspacePreparedMarkdownSave(text: text, previousText: saved)
        }.value
        return Self(sessionIdentity: ObjectIdentifier(session), version: version, content: content)
    }

    func content(for session: DocumentSession) -> WorkspacePreparedMarkdownSave? {
        sessionIdentity == ObjectIdentifier(session) && version == session.version ? content : nil
    }
}

struct SessionBackgroundTask {
    let token: UUID
    let task: Task<Void, Never>
}

@MainActor
extension AppState {
    /// `isSaving` is unpublished. A menu refresh during the write would see Save
    /// disabled, so the flag is cleared and the menu re-reads only after it returns.
    private func endSynchronousSave() {
        registry.isSaving = false
        registry.noteMenuEnablementDidChange()
    }

    /// Unified save-blocking predicate shared by `save(session:)` and `canAutosave(session:)`.
    func saveBlockingError(
        for session: DocumentSession, at url: URL, requiresWriteAuthority: Bool, includesSaveAsPanel: Bool = true
    ) -> Error? {
        let id = ObjectIdentifier(session)
        let record = registry.table[session: id]
        if record.hasMutationWriteFence || record.hasIndeterminateMutation
            || (includesSaveAsPanel && record.isSaveAsPanelOpen)
        {
            return AppStateError.workspaceMutationInProgress(url)
        }
        if hasPendingEditorSource(for: session) {
            return AppStateError.pendingEditorSource(url)
        }
        if let indeterminate = record.indeterminateWrite {
            return MarkdownFileStoreError.writeRequiresReconciliation(
                record.indeterminateWriteContext?.location.fileURL ?? url,
                indeterminate
            )
        }
        if isDetachedFromMissingFile(at: url) {
            return AppStateError.missingFile(url)
        }
        if requiresWriteAuthority, managedSessionWriteContext(for: session) == nil {
            return AppStateError.invalidSessionIdentity(url)
        }
        let urlRecord = registry.table[url: url]
        let hasExternalPrompt = registry.connectedWindows.contains {
            $0.externalChangePrompt.map { exactFileURLSpellingMatches($0.fileURL, url) } ?? false
        }
        if urlRecord.pendingExternalText != nil || urlRecord.pendingExternalFileVersion != nil
            || hasExternalPrompt || record.externalReloadTask != nil
            || record.pendingExternalReloadApplication != nil
            || urlRecord.deferredExternalResolution != nil || record.externalDiskInspectionTask != nil
        {
            return AppStateError.unresolvedExternalChange(url)
        }
        return nil
    }

    func save(session: DocumentSession, preparedAutosave: PreparedAutosave? = nil) throws {
        try validateWorkspaceMutationRecoveryStoresLoaded(
            at: sessionStateURL(for: session) ?? session.fileURL
        )
        guard session.fileURL != nil, let url = sessionStateURL(for: session) else { return }
        if let blockingError = saveBlockingError(for: session, at: url, requiresWriteAuthority: true) {
            throw blockingError
        }
        guard let writeContext = managedSessionWriteContext(for: session) else {
            throw AppStateError.invalidSessionIdentity(url)
        }

        cancelAutosave(for: session)
        registry.isSaving = true
        defer { endSynchronousSave() }

        let text = session.text
        if hasConflictingPhysicalSessionOwnership(writeContext.expectedIdentity, excluding: session) {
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
        let id = ObjectIdentifier(session)
        let destination = writeContext.location.fileURL
        let cleanupResult: WorkspaceDurableFileWrite?
        let textDigest: String
        switch outcome {
        case let .committedAndDurable(result):
            textDigest = result.sha256Digest ?? Self.contentHash(text)
            cleanupResult = result.cleanupState == .none ? nil : result
            registry.setIndeterminateWrite(nil, for: id)
            registry.table[session: id].indeterminateWriteContext = nil
            let preparedAuthority = rebindEditorImageAssetDocumentAuthorityAfterSave(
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
                preparedImageAssetAuthority: preparedAuthority
            )
        case let .notCommitted(result):
            if result.reason == .changedIdentity || result.reason == .changedContent {
                handleExternalChange(for: session)
            }
            throw notCommittedFileWriteError(result, destinationURL: destination)
        case let .committedButIndeterminate(result):
            registry.setIndeterminateWrite(result, for: id)
            registry.table[session: id].indeterminateWriteContext = IndeterminateSessionWriteContext(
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
        registry.sessionPolicy.updateDirtyState(for: destination, isDirty: false)
        registry.setDetached(false, for: destination)
        registry.table[url: destination].lastKnownDiskHash = textDigest
        registry.table[url: destination].lastKnownDiskModificationDate = nil
        if let cleanupResult {
            presentCommittedFileWriteCleanup(cleanupResult, destinationURL: destination)
        }
    }

    /// The write authority for `stateURL`, the session's state URL. Once `save(session:)` has
    /// refused an indeterminate write, that URL is the file the binding or proof names. A
    /// session with neither has no authority to write.
    private func managedSessionWriteContext(for session: DocumentSession) -> ManagedSessionWriteContext? {
        if let binding = anchoredSessionFileBinding(for: session) {
            return ManagedSessionWriteContext(
                location: binding.location,
                expectedIdentity: binding.identity,
                expectation: .existingContent(binding.identity, sha256Digest: binding.sha256Digest)
            )
        }
        if case let .proven(proof)? = registry.table[session: ObjectIdentifier(session)].unanchoredOwnershipProof {
            return ManagedSessionWriteContext(
                location: proof.location,
                expectedIdentity: proof.identity,
                expectation: .existingContent(proof.identity, sha256Digest: proof.sha256Digest)
            )
        }
        return nil
    }

    /// Whether `url`'s document is detached from its missing file. The session may be shown
    /// by another window, whose missing-file prompt blocks this save too.
    private func isDetachedFromMissingFile(at url: URL) -> Bool {
        registry.table[url: url].isDetached || registry.connectedWindows.contains {
            $0.missingFilePrompt.map { exactFileURLSpellingMatches($0.fileURL, url) } ?? false
        }
    }

    func performAnchoredFileSave(
        text: String,
        at location: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceNoFollowFileWriteExpectation,
        prepared: WorkspacePreparedMarkdownSave? = nil
    ) throws -> WorkspaceFileWriteOutcome {
        if let override = registry.anchoredFileSaveOverride {
            return try override(text, location, expectation)
        }
        if let prepared {
            return try registry.fileStore.save(prepared, at: location, expecting: expectation)
        }
        return try registry.fileStore.save(text: text, at: location, expecting: expectation)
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

    func presentCommittedFileWriteCleanup(_ result: WorkspaceDurableFileWrite, destinationURL: URL) {
        guard result.cleanupState != .none else { return }
        retainCommittedFileWriteCleanupNotice(result, destinationURL: destinationURL)
        present(
            MarkdownFileStoreError.committedWithCleanupRequired(destinationURL, result),
            title: "File Saved; Cleanup Required"
        )
    }

    func retainCommittedFileWriteCleanupNotice(_ result: WorkspaceDurableFileWrite, destinationURL: URL) {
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
        guard !registry.fileWriteArtifactNotices.contains(notice) else { return }
        registry.fileWriteArtifactNotices.append(notice)
        KeyWindowRouter.shared.routeNotice(notice.id, owner: self)
    }

    /// Acknowledges one retained cleanup artifact without mutating the artifact itself. Removing
    /// the notice also releases the notice's exact filesystem authority when no other owner needs it.
    func acknowledgeFileWriteArtifactNotice(id: FileWriteArtifactNotice.ID) {
        registry.fileWriteArtifactNotices.removeAll { $0.id == id }
        KeyWindowRouter.shared.forgetNotice(id)
    }

    func moveCurrentDocumentWorkToBackgroundBeforeSwitch() {
        moveCurrentAutosaveToBackground(for: shownSession)
    }

    // MARK: - Autosave

    @discardableResult
    func flushAutosaveIfNeeded() -> [ObjectIdentifier: Error] {
        let sessions = registry.sessions(from: [.windowDocuments, .warmCache, .retired]).sorted {
            ($0.fileURL?.absoluteString ?? "").utf8.lexicographicallyPrecedes(
                ($1.fileURL?.absoluteString ?? "").utf8
            )
        }
        var failures: [ObjectIdentifier: Error] = [:]
        for session in sessions where session.isDirty && canAutosave(session: session) {
            do {
                try save(session: session)
            } catch {
                failures[ObjectIdentifier(session)] = error
                present(error, title: "Could Not Save Changes", for: session)
            }
        }
        return failures
    }

    func scheduleAutosave() {
        let session = shownSession
        guard KeyWindowRouter.shared.isHome(self) else {
            scheduleBackgroundAutosave(for: session)
            return
        }
        cancelBackgroundAutosave(for: session)
        registry.autosaveTask?.cancel()
        guard canAutosave(session: session) else { return }

        let delay = UInt64(preferences.autosaveIntervalSeconds * 1_000_000_000)
        registry.autosaveTask = Task { @MainActor [weak self, weak session] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard !Task.isCancelled, let self, let session, shownSession === session else { return }
            let prepared = await PreparedAutosave.prepare(for: session)
            guard !Task.isCancelled, shownSession === session else { return }
            registry.autosaveTask = nil
            guard session.isDirty, canAutosave(session: session) else { return }
            do { try save(session: session, preparedAutosave: prepared) } catch { present(
                error,
                title: "Autosave Failed"
            ) }
        }
    }

    func scheduleAutosave(for session: DocumentSession) {
        guard session === shownSession, KeyWindowRouter.shared.isHome(self) else {
            scheduleBackgroundAutosave(for: session)
            return
        }
        scheduleAutosave()
    }

    func moveCurrentAutosaveToBackground(for session: DocumentSession) {
        guard session === shownSession else { return }
        guard KeyWindowRouter.shared.isHome(self) else {
            if session.isDirty, registry.table[session: ObjectIdentifier(session)].autosaveTask == nil {
                scheduleBackgroundAutosave(for: session)
            }
            return
        }
        let shouldReschedule = registry.autosaveTask != nil && session.isDirty
        registry.autosaveTask?.cancel()
        registry.autosaveTask = nil
        if shouldReschedule { scheduleBackgroundAutosave(for: session) }
    }

    private func scheduleBackgroundAutosave(for session: DocumentSession) {
        cancelBackgroundAutosave(for: session)
        guard session.isDirty, canAutosave(session: session) else { return }

        let id = ObjectIdentifier(session)
        let token = UUID()
        let delay = UInt64(preferences.autosaveIntervalSeconds * 1_000_000_000)
        let task = Task { @MainActor [weak self, registry, weak session] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard let session, !Task.isCancelled,
                  registry.table[session: id].autosaveTask?.token == token else { return }
            let prepared = await PreparedAutosave.prepare(for: session)
            guard !Task.isCancelled, registry.table[session: id].autosaveTask?.token == token else { return }
            registry.table[session: id].autosaveTask = nil
            let surviving = self
                ?? KeyWindowRouter.shared.home(for: registry)
                ?? KeyWindowRouter.shared.closedOwner(for: registry)
                ?? WorkspaceSceneReopener.shared.knownOwner.flatMap { $0.registry === registry ? $0 : nil }
            guard let facade = surviving, session.isDirty, facade.canAutosave(session: session) else { return }
            do { try facade.save(session: session, preparedAutosave: prepared) } catch { facade.present(
                error,
                title: "Autosave Failed",
                for: session
            ) }
        }
        registry.table[session: id].autosaveTask = SessionBackgroundTask(token: token, task: task)
    }

    /// Any window may cancel. The shared foreground timer always belongs to the home window's document.
    func cancelAutosave(for session: DocumentSession) {
        let home = KeyWindowRouter.shared.home(for: registry) ?? self
        if home.shownSession === session {
            registry.autosaveTask?.cancel()
            registry.autosaveTask = nil
        }
        cancelBackgroundAutosave(for: session)
    }

    func cancelBackgroundAutosave(for session: DocumentSession) {
        let id = ObjectIdentifier(session)
        registry.table[session: id].autosaveTask?.task.cancel()
        registry.table[session: id].autosaveTask = nil
    }

    func canAutosave(session: DocumentSession) -> Bool {
        guard !hasWorkspaceMutationRecoveryLoadFailure,
              let url = sessionStateURL(for: session),
              registry.isShownByAnyWindow(session) || registry.isWarmSession(session, at: url)
              || isRetiredEditorSession(session)
        else { return false }
        return saveBlockingError(for: session, at: url, requiresWriteAuthority: false) == nil
            && !isSaveBlockedByWindowPrompt(at: url)
    }

    /// Whether any connected window's external-change or missing-file prompt names `url`.
    /// A prompt blocks that file's save and autosave from every window (§3.4 I3).
    func isSaveBlockedByWindowPrompt(at url: URL) -> Bool {
        registry.connectedWindows.contains { window in
            window.saveBlockingPromptURLs.contains { exactFileURLSpellingMatches($0, url) }
        }
    }
}
