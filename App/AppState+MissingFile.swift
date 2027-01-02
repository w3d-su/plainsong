import AppKit
import Foundation
import MarkdownCore
import WorkspaceKit

private struct CompletedDetachedSaveCopy {
    let session: DocumentSession
    let text: String
    let oldURL: URL
    let retirement: RetiredEditorDocumentSession?
    let binding: AnchoredWorkspaceSessionFileBinding
    let preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority
    let cleanupResult: WorkspaceDurableFileWrite?
}

@MainActor
extension AppState {
    /// Whether the shown detached document was edited beyond the text its file last held
    /// (M2): it was dirty when the file vanished, or has changed since.
    var missingFileHasEditsBeyondLastDiskText: Bool {
        windowState.missingFilePrompt.map { !isUneditedSinceCleanDetach(shownSession, at: $0.fileURL) } ?? false
    }

    func saveMissingFileCopy() {
        guard let prompt = windowState.missingFilePrompt else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = prompt.fileURL.lastPathComponent
        panel.directoryURL = prompt.fileURL.deletingLastPathComponent()
        panel.allowedContentTypes = Self.supportedContentTypes
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try saveDetachedCurrentDocument(to: url) } catch { present(error, title: "Could Not Save Copy") }
    }

    func closeMissingFile() {
        guard let prompt = windowState.missingFilePrompt else { return }
        do { try validateWorkspaceMutationRecoveryStoresLoaded(at: prompt.fileURL) } catch { present(
            error,
            title: "Could Not Close File"
        )
        return
        }
        let key = prompt.fileURL
        guard let currentStateURL = sessionStateURL(for: shownSession),
              exactFileURLSpellingMatches(currentStateURL, key)
        else {
            windowState.missingFilePrompt = nil
            return
        }
        let closingSession = shownSession
        let id = ObjectIdentifier(closingSession)
        if let indeterminate = registry.table[session: id].indeterminateWrite {
            let url = registry.table[session: id].indeterminateWriteContext?.location.fileURL ?? prompt.fileURL
            present(
                MarkdownFileStoreError.writeRequiresReconciliation(url, indeterminate),
                title: "Could Not Close File"
            )
            return
        }
        releaseFromClosedWindow(closingSession)
        let empty = DocumentSession()
        if isPreservedForAnotherWindow(closingSession) {
            // The other window keeps the document, its unsaved text and its warning.
            windowState.missingFilePrompt = nil
            deselectWorkspaceTreeRow()
            setCurrentDocument(empty)
            retainUnanchoredManagedSessionOwnership(for: empty)
            promoteNextWorkspaceMutationRecoverySessionIfNeeded()
            return
        }
        guard clearWorkspaceMutationTextRecovery(for: closingSession) else { return }
        discardRetiredEditorDocumentSession(closingSession, canonicalURL: key)
        clearSessionState(for: closingSession, fallbackURL: key)
        cancelPendingEditorNavigationIfNeeded()
        deselectWorkspaceTreeRow()
        shownSession = empty
        retainUnanchoredManagedSessionOwnership(for: empty)
        refreshWorkspaceWatcherEventFilter()
        observeCurrentDocument()
        scheduleCompletionWorkspaceRefresh()
        notifyEditorFindDocumentDidSwitch()
        promoteNextWorkspaceMutationRecoverySessionIfNeeded()
    }

    /// The app-owned window keeps its document for the next scene after it closes. Nobody sees
    /// it there, so it must not hold a document that the user closes in an open window.
    private func releaseFromClosedWindow(_ session: DocumentSession) {
        guard let closed = KeyWindowRouter.shared.closedOwner(for: registry), closed !== self,
              closed.shownSession === session else { return }
        let empty = DocumentSession()
        closed.deselectWorkspaceTreeRow()
        closed.setCurrentDocument(empty, requestingEditorFocus: false)
        closed.retainUnanchoredManagedSessionOwnership(for: empty)
    }

    private func deselectWorkspaceTreeRow() {
        guard var tree = workspaceTree, tree.selectedNode != nil else { return }
        tree.selectNode(id: nil)
        workspaceTree = tree
    }

    func restoreRecoveryPrompt(for session: DocumentSession) {
        let windows = registry.connectedWindows.filter { $0.shownSession === session }
        guard !windows.isEmpty else { return }
        func clearAll() {
            for window in windows {
                window.externalChangePrompt = nil
                window.missingFilePrompt = nil
                window.indeterminateFileWriteReconciliationPrompt = nil
            }
        }
        let sessionRecord = registry.table[session: ObjectIdentifier(session)]
        if sessionRecord.mutationRecoveryID != nil {
            clearAll()
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        refreshWorkspaceMutationReconciliationPrompt()
        guard let stateURL = sessionStateURL(for: session) else {
            clearAll()
            return
        }
        let urlRecord = registry.table[url: stateURL]
        if sessionRecord.indeterminateWrite != nil {
            refreshIndeterminateFileWriteReconciliation(for: session)
        } else if urlRecord.isDetached {
            clearAll()
            for window in windows {
                window.missingFilePrompt = MissingFilePrompt(fileURL: stateURL)
            }
        } else if urlRecord.pendingExternalText != nil || urlRecord.pendingExternalFileVersion != nil {
            clearAll()
            for window in windows {
                window.externalChangePrompt = ExternalChangePrompt(fileURL: stateURL)
            }
            resolveDeferredExternalChangeIfPossible(for: session)
        } else {
            clearAll()
        }
    }

    func clearPromptsNotMatchingCurrentDocument() {
        refreshWorkspaceMutationReconciliationPrompt()
        guard let url = sessionStateURL(for: shownSession) else {
            windowState.externalChangePrompt = nil
            windowState.missingFilePrompt = nil
            windowState.indeterminateFileWriteReconciliationPrompt = nil
            return
        }
        if let prompt = windowState.externalChangePrompt, !exactFileURLSpellingMatches(prompt.fileURL, url) {
            windowState.externalChangePrompt = nil
        }
        if let prompt = windowState.missingFilePrompt, !exactFileURLSpellingMatches(prompt.fileURL, url) {
            windowState.missingFilePrompt = nil
        }
        if let prompt = windowState.indeterminateFileWriteReconciliationPrompt,
           !exactFileURLSpellingMatches(prompt.fileURL, url)
        {
            windowState.indeterminateFileWriteReconciliationPrompt = nil
        }
    }

    func saveDetachedCurrentDocument(to destinationURL: URL) throws {
        guard let oldURL = windowState.missingFilePrompt?.fileURL,
              let currentStateURL = sessionStateURL(for: shownSession),
              exactFileURLSpellingMatches(currentStateURL, oldURL)
        else { return }
        try saveShownSessionCopy(from: oldURL, to: destinationURL)
    }

    func saveShownSessionCopy(from oldURL: URL, to destinationURL: URL) throws {
        try validateWorkspaceMutationRecoveryStoresLoaded(at: oldURL)
        let session = shownSession
        let id = ObjectIdentifier(session)
        guard !isExternalSourceMutationFenced(for: session),
              registry.table[session: id].externalDiskInspectionTask == nil
        else { throw AppStateError.unresolvedExternalChange(oldURL) }
        guard !hasPendingEditorSource(for: session) else { throw AppStateError.pendingEditorSource(oldURL) }

        let retirement = try validatedRetirementForSaveCopy(session: session, oldURL: oldURL)
        let text = session.text
        let saveCopyLocation = try workspaceSaveCopyLocation(for: destinationURL, session: session)
        let destination = saveCopyLocation.fileURL
        if let existing = registry.warmSession(at: destination), existing !== session {
            throw AppStateError.invalidSessionIdentity(destination)
        }
        let inspection = try validateWorkspaceSaveCopyDestinationOwnership(at: saveCopyLocation, excluding: session)
        if let recovery = registry.table[session: id].textRecoveryContext,
           workspaceSaveCopyFileURLsMayAlias(
               recovery.originalURL, destination, parentIsCaseSensitive: inspection.parentIsCaseSensitive
           )
        {
            throw AppStateError.recoveryDestinationConflictsOriginal(destination)
        }
        let destinationImageAuthority = try prepareEditorImageAssetDocumentDestinationAuthority(at: saveCopyLocation)
        let expectation = try workspaceSaveCopyExpectation(
            for: session, at: saveCopyLocation, initialInspection: inspection
        )
        try destinationImageAuthority.validateParentNamespaceBinding()
        let outcome = try performAnchoredFileSave(text: text, at: saveCopyLocation, expecting: expectation)
        try finishShownSessionCopySave(
            outcome, session: session, text: text, oldURL: oldURL,
            saveCopyLocation: saveCopyLocation, retirement: retirement,
            destinationImageAuthority: destinationImageAuthority
        )
    }

    // swiftlint:disable:next function_parameter_count
    private func finishShownSessionCopySave(
        _ outcome: WorkspaceFileWriteOutcome,
        session: DocumentSession, text: String, oldURL: URL,
        saveCopyLocation: WorkspaceFileSystemLocation, retirement: RetiredEditorDocumentSession?,
        destinationImageAuthority: PreparedImageAssetDestinationAuthority
    ) throws {
        let destination = saveCopyLocation.fileURL
        switch outcome {
        case let .committedAndDurable(result):
            let preparedImageAuthority = try bindCommittedSaveCopyAuthorityOrQuarantine(
                destinationAuthority: destinationImageAuthority, durableResult: result,
                session: session, text: text, oldURL: oldURL, location: saveCopyLocation, retirement: retirement
            )
            let binding = AnchoredWorkspaceSessionFileBinding(
                location: saveCopyLocation, identity: result.metadata.identity,
                sha256Digest: result.sha256Digest ?? WorkspaceSearchContentFingerprint(text: text).sha256Digest
            )
            completeDetachedSaveCopy(CompletedDetachedSaveCopy(
                session: session, text: text, oldURL: oldURL, retirement: retirement, binding: binding,
                preparedImageAssetAuthority: preparedImageAuthority,
                cleanupResult: result.cleanupState == .none ? nil : result
            ))
        case let .notCommitted(result):
            throw notCommittedFileWriteError(result, destinationURL: destination)
        case let .committedButIndeterminate(result):
            quarantineIndeterminateSaveCopy(
                session: session, text: text, oldURL: oldURL, location: saveCopyLocation,
                result: result, retirement: retirement
            )
            throw MarkdownFileStoreError.writeRequiresReconciliation(destination, result)
        }
    }

    func refreshIndeterminateFileWriteReconciliation() {
        refreshIndeterminateFileWriteReconciliation(for: shownSession)
    }

    // swiftlint:disable:next function_parameter_count
    private func bindCommittedSaveCopyAuthorityOrQuarantine(
        destinationAuthority: PreparedImageAssetDestinationAuthority, durableResult: WorkspaceDurableFileWrite,
        session: DocumentSession, text: String, oldURL: URL, location: WorkspaceFileSystemLocation,
        retirement: RetiredEditorDocumentSession?
    ) throws -> PreparedEditorImageAssetDocumentAuthority {
        do {
            return try destinationAuthority.bindWrittenDocument(expectedIdentity: durableResult.metadata.identity)
        } catch {
            let result = WorkspaceIndeterminateFileWrite(
                reason: (error as? WorkspaceAnchoredFileSystemError) ?? .namespaceChanged,
                preparedMetadata: durableResult.metadata, recoveryArtifact: durableResult.cleanupState
            )
            retainCommittedFileWriteCleanupNotice(durableResult, destinationURL: location.fileURL)
            quarantineIndeterminateSaveCopy(
                session: session, text: text, oldURL: oldURL, location: location, result: result, retirement: retirement
            )
            throw MarkdownFileStoreError.writeRequiresReconciliation(location.fileURL, result)
        }
    }

    private func completeDetachedSaveCopy(_ completed: CompletedDetachedSaveCopy) {
        let destination = completed.binding.location.fileURL
        clearSessionState(
            for: completed.session,
            fallbackURL: completed.oldURL,
            removesEditorBindingRegistration: false
        )
        rehomeRetirement(completed.retirement, session: completed.session, from: completed.oldURL, to: destination)
        _ = advanceSessionLifecycle(for: completed.session)
        completed.session.markSaved(text: completed.text, url: destination)
        _ = clearWorkspaceMutationTextRecovery(for: completed.session)
        registry.setWarmSession(completed.session, at: destination)
        adoptAnchoredFileBinding(
            completed.binding, for: completed.session,
            preparedImageAssetAuthority: completed.preparedImageAssetAuthority,
            allowsImageAssetAuthorityBootstrap: true
        )
        registry.table[url: destination].lastKnownDiskHash = Self.contentHash(completed.text)
        registry.table[url: destination].lastKnownDiskModificationDate = nil
        handleSessionAccess(url: destination, isDirty: false)
        // Rekey Find only once the retained binding names the destination: identity comes
        // from `sessionStateURL`, so notifying before `adoptAnchoredFileBinding` would
        // rebind Find to the *old* URL and never correct itself.
        notifyEditorFindDocumentIdentityDidRekey(inWindowsShowing: completed.session)
        rememberRecentItem(destination)
        restoreRecoveryPrompt(for: completed.session)
        finishRetiredEditorDocumentSessionIfPossible(for: completed.session)
        if let cleanup = completed.cleanupResult {
            presentCommittedFileWriteCleanup(cleanup, destinationURL: destination)
        }
        promoteNextWorkspaceMutationRecoverySessionIfNeeded()
    }

    private func validatedRetirementForSaveCopy(
        session: DocumentSession, oldURL: URL
    ) throws -> RetiredEditorDocumentSession? {
        let retirement = registry.table[url: oldURL].retiredSession
        if let retirement {
            guard retirement.canonicalURL == oldURL, retirement.session === session else {
                throw AppStateError.duplicateSessionOwnership(oldURL)
            }
            let live = liveEditorDocumentBindingInstallations(for: session)
            guard retirement.awaitingInstallations == live, live.allSatisfy({
                retirement.bindingIDs.contains($0.bindingID) && registry.editorBindingInstallations[$0] === session
                    && registry.editorDocumentBindingSessions[$0.bindingID] === session
            }) else { throw AppStateError.invalidSessionIdentity(oldURL) }
        }
        let hasOtherRetirement = registry.table.urls.contains {
            !exactFileURLSpellingMatches($0.key, oldURL) && $0.value.retiredSession?.session === session
        }
        if hasOtherRetirement { throw AppStateError.duplicateSessionOwnership(oldURL) }
        return retirement
    }

    private func rehomeRetirement(
        _ retirement: RetiredEditorDocumentSession?, session: DocumentSession, from oldURL: URL, to destination: URL
    ) {
        guard let retirement else { return }
        registry.table[url: oldURL].retiredSession = nil
        registry.table[url: destination].retiredSession = RetiredEditorDocumentSession(
            canonicalURL: destination, session: session, bindingIDs: retirement.bindingIDs,
            awaitingInstallations: retirement.awaitingInstallations,
            securityScopedAuthorityOwners: retirement.securityScopedAuthorityOwners
        )
    }

    private func workspaceSaveCopyExpectation(
        for session: DocumentSession, at location: WorkspaceFileSystemLocation,
        initialInspection: WorkspaceNoFollowFileTargetInspection?
    ) throws -> WorkspaceNoFollowFileWriteExpectation {
        let record = registry.table[session: ObjectIdentifier(session)]
        if let indeterminate = record.indeterminateWrite {
            guard record.indeterminateWriteContext?.location == location,
                  case .missing = initialInspection?.state
            else {
                throw MarkdownFileStoreError.writeRequiresReconciliation(location.fileURL, indeterminate)
            }
            return .missing
        }
        guard let initialInspection else { throw WorkspaceAnchoredFileSystemError.unreadable }
        return switch initialInspection.state {
        case let .regular(identity): .existing(identity)
        case .missing: .missing
        }
    }

    // swiftlint:disable:next function_parameter_count
    private func quarantineIndeterminateSaveCopy(
        session: DocumentSession, text: String, oldURL: URL, location: WorkspaceFileSystemLocation,
        result: WorkspaceIndeterminateFileWrite, retirement: RetiredEditorDocumentSession?
    ) {
        let context = IndeterminateSessionWriteContext(
            location: location, preparedSHA256Digest: WorkspaceSearchContentFingerprint(text: text).sha256Digest
        )
        let id = ObjectIdentifier(session)
        clearSessionState(for: session, fallbackURL: oldURL, removesEditorBindingRegistration: false)
        rehomeRetirement(retirement, session: session, from: oldURL, to: context.location.fileURL)
        _ = advanceSessionLifecycle(for: session)
        registry.setIndeterminateWrite(result, for: id)
        registry.table[session: id].indeterminateWriteContext = context
        registry.setWarmSession(session, at: context.location.fileURL)
        session.reset(text: text, url: context.location.fileURL, fileKind: session.fileKind, isDirty: true)
        handleSessionAccess(url: context.location.fileURL, isDirty: true)
        notifyEditorFindDocumentIdentityDidRekey(inWindowsShowing: session)
        cancelAutosave(for: session)
        refreshIndeterminateFileWriteReconciliation(for: session)
    }

    private func workspaceSaveCopyLocation(
        for destinationURL: URL, session: DocumentSession
    ) throws -> WorkspaceFileSystemLocation {
        let record = registry.table[session: ObjectIdentifier(session)]
        if let indeterminate = record.indeterminateWrite {
            guard let ctx = record.indeterminateWriteContext,
                  exactFileURLSpellingMatches(destinationURL, ctx.location.fileURL),
                  WorkspaceNoFollowFileInspector.status(at: ctx.location) == .missing
            else {
                refreshIndeterminateFileWriteReconciliation(for: session)
                throw MarkdownFileStoreError.writeRequiresReconciliation(
                    record.indeterminateWriteContext?.location.fileURL ?? destinationURL, indeterminate
                )
            }
            return ctx.location
        }
        guard let workspaceRootURL else { return try WorkspaceFileSystemLocation(fileURL: destinationURL) }
        if let authority = workspaceRootContext.workspaceSearchRootAuthority,
           let rel = try? authority.relativePath(forFileURL: destinationURL)
        {
            guard workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration
            else { throw WorkspaceAnchoredFileSystemError.namespaceChanged }
            return try authority.location(relativePath: rel)
        }
        guard !Self.isDescendant(destinationURL, of: workspaceRootURL) else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        do { return try WorkspaceFileSystemLocation(fileURL: destinationURL) } catch {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }
}
