import AppKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    /// Whether the shown detached document was edited beyond the text its file last held
    /// (M2): it was dirty when the file vanished, or has changed since.
    var missingFileHasEditsBeyondLastDiskText: Bool {
        guard let prompt = missingFilePrompt else { return false }
        return !isUneditedSinceCleanDetach(shownSession, at: prompt.fileURL)
    }

    func saveMissingFileCopy() {
        guard let prompt = missingFilePrompt else { return }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = prompt.fileURL.lastPathComponent
        panel.directoryURL = prompt.fileURL.deletingLastPathComponent()
        panel.allowedContentTypes = Self.supportedContentTypes

        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            try saveDetachedCurrentDocument(to: url)
        } catch {
            present(error, title: "Could Not Save Copy")
        }
    }

    func closeMissingFile() {
        guard let prompt = missingFilePrompt else { return }
        do {
            try validateWorkspaceMutationRecoveryStoresLoaded(at: prompt.fileURL)
        } catch {
            present(error, title: "Could Not Close File")
            return
        }
        let key = prompt.fileURL
        guard let currentStateURL = sessionStateURL(for: shownSession),
              exactFileURLSpellingMatches(currentStateURL, key)
        else {
            missingFilePrompt = nil
            return
        }

        let closingSession = shownSession
        let sessionIdentity = ObjectIdentifier(closingSession)
        if let indeterminate = indeterminateSessionWrites[sessionIdentity] {
            let retainedURL = indeterminateSessionWriteContexts[sessionIdentity]?.location.fileURL
                ?? prompt.fileURL
            present(
                MarkdownFileStoreError.writeRequiresReconciliation(
                    retainedURL,
                    indeterminate
                ),
                title: "Could Not Close File"
            )
            return
        }
        guard clearWorkspaceMutationTextRecovery(for: closingSession) else { return }
        discardRetiredEditorDocumentSession(closingSession, canonicalURL: key)
        clearSessionState(for: closingSession, fallbackURL: key)
        cancelPendingEditorNavigationIfNeeded()
        if var tree = workspaceTree, tree.selectedNode != nil {
            tree.selectNode(id: nil)
            workspaceTree = tree
        }
        let empty = DocumentSession()
        shownSession = empty
        retainUnanchoredManagedSessionOwnership(for: empty)
        refreshWorkspaceWatcherEventFilter()
        observeCurrentDocument()
        scheduleCompletionWorkspaceRefresh()
        notifyEditorFindDocumentDidSwitch()
        promoteNextWorkspaceMutationRecoverySessionIfNeeded()
    }

    func restoreRecoveryPrompt(for session: DocumentSession) {
        let windows = registry.connectedWindows.filter { $0.shownSession === session }
        guard !windows.isEmpty else { return }
        if workspaceMutationRecoveryIDBySession[ObjectIdentifier(session)] != nil {
            for window in windows {
                window.externalChangePrompt = nil
                window.missingFilePrompt = nil
                window.indeterminateFileWriteReconciliationPrompt = nil
            }
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        refreshWorkspaceMutationReconciliationPrompt()
        guard let stateURL = sessionStateURL(for: session) else {
            for window in windows {
                window.externalChangePrompt = nil
                window.missingFilePrompt = nil
                window.indeterminateFileWriteReconciliationPrompt = nil
            }
            return
        }

        if indeterminateSessionWrites[ObjectIdentifier(session)] != nil {
            refreshIndeterminateFileWriteReconciliation(for: session)
        } else if detachedSessionURLs.contains(stateURL) {
            for window in windows {
                window.externalChangePrompt = nil
                window.indeterminateFileWriteReconciliationPrompt = nil
                window.missingFilePrompt = MissingFilePrompt(fileURL: stateURL)
            }
        } else if pendingExternalTexts[stateURL] != nil ||
            pendingExternalFileVersions[stateURL] != nil
        {
            for window in windows {
                window.missingFilePrompt = nil
                window.indeterminateFileWriteReconciliationPrompt = nil
                window.externalChangePrompt = ExternalChangePrompt(fileURL: stateURL)
            }
            resolveDeferredExternalChangeIfPossible(for: session)
        } else {
            for window in windows {
                window.externalChangePrompt = nil
                window.missingFilePrompt = nil
                window.indeterminateFileWriteReconciliationPrompt = nil
            }
        }
    }

    func clearPromptsNotMatchingCurrentDocument() {
        guard let url = sessionStateURL(for: shownSession) else {
            externalChangePrompt = nil
            missingFilePrompt = nil
            indeterminateFileWriteReconciliationPrompt = nil
            refreshWorkspaceMutationReconciliationPrompt()
            return
        }
        refreshWorkspaceMutationReconciliationPrompt()

        if let prompt = externalChangePrompt,
           !exactFileURLSpellingMatches(prompt.fileURL, url)
        {
            externalChangePrompt = nil
        }
        if let prompt = missingFilePrompt,
           !exactFileURLSpellingMatches(prompt.fileURL, url)
        {
            missingFilePrompt = nil
        }
        if let prompt = indeterminateFileWriteReconciliationPrompt,
           !exactFileURLSpellingMatches(prompt.fileURL, url)
        {
            indeterminateFileWriteReconciliationPrompt = nil
        }
    }

    func saveDetachedCurrentDocument(to destinationURL: URL) throws {
        guard let oldURL = missingFilePrompt?.fileURL,
              let currentStateURL = sessionStateURL(for: shownSession),
              exactFileURLSpellingMatches(currentStateURL, oldURL)
        else {
            return
        }
        try saveShownSessionCopy(from: oldURL, to: destinationURL)
    }

    // Writes the shown session's text to `destinationURL` and rehomes the session there.
    // Missing File Save Copy and File › Save As (`AppState+SaveAs.swift`) share this path;
    // each caller proves first that `oldURL` is the shown session's state URL. The file at
    // `oldURL`, if it still exists, is left as it was on disk.
    // swiftlint:disable:next function_body_length
    func saveShownSessionCopy(from oldURL: URL, to destinationURL: URL) throws {
        try validateWorkspaceMutationRecoveryStoresLoaded(at: oldURL)

        let session = shownSession
        let sessionIdentity = ObjectIdentifier(session)
        guard !isExternalSourceMutationFenced(for: session),
              externalDiskInspectionTasks[sessionIdentity] == nil
        else {
            throw AppStateError.unresolvedExternalChange(oldURL)
        }
        guard !hasPendingEditorSource(for: session) else {
            throw AppStateError.pendingEditorSource(oldURL)
        }
        let retirement = try validatedRetirementForSaveCopy(
            session: session,
            oldURL: oldURL
        )
        let text = session.text
        let saveCopyLocation = try workspaceSaveCopyLocation(
            for: destinationURL,
            session: session
        )
        let destination = saveCopyLocation.fileURL
        if let existingSession = registry.warmSession(at: destination), existingSession !== session {
            throw AppStateError.invalidSessionIdentity(destination)
        }
        let saveCopyInspection = try validateWorkspaceSaveCopyDestinationOwnership(
            at: saveCopyLocation,
            excluding: session
        )
        if let recovery = workspaceMutationTextRecoveryContexts[sessionIdentity],
           workspaceSaveCopyFileURLsMayAlias(
               recovery.originalURL,
               saveCopyLocation.fileURL,
               parentIsCaseSensitive: saveCopyInspection.parentIsCaseSensitive
           )
        {
            throw AppStateError.recoveryDestinationConflictsOriginal(
                saveCopyLocation.fileURL
            )
        }
        let destinationImageAssetAuthority =
            try prepareEditorImageAssetDocumentDestinationAuthority(
                at: saveCopyLocation
            )

        let anchoredBinding: AnchoredWorkspaceSessionFileBinding
        let preparedImageAssetAuthority: PreparedEditorImageAssetDocumentAuthority
        let cleanupResult: WorkspaceDurableFileWrite?
        let expectation = try workspaceSaveCopyExpectation(
            for: session,
            at: saveCopyLocation,
            initialInspection: saveCopyInspection
        )
        try destinationImageAssetAuthority.validateParentNamespaceBinding()
        let outcome = try performAnchoredFileSave(
            text: text,
            at: saveCopyLocation,
            expecting: expectation
        )
        switch outcome {
        case let .committedAndDurable(result):
            cleanupResult = result.cleanupState == .none ? nil : result
            preparedImageAssetAuthority = try bindCommittedSaveCopyAuthorityOrQuarantine(
                destinationAuthority: destinationImageAssetAuthority,
                durableResult: result,
                session: session,
                text: text,
                oldURL: oldURL,
                location: saveCopyLocation,
                retirement: retirement
            )
            anchoredBinding = AnchoredWorkspaceSessionFileBinding(
                location: saveCopyLocation,
                identity: result.metadata.identity,
                sha256Digest: result.sha256Digest ?? WorkspaceSearchContentFingerprint(text: text).sha256Digest
            )
        case let .notCommitted(result):
            throw notCommittedFileWriteError(result, destinationURL: destination)
        case let .committedButIndeterminate(result):
            quarantineIndeterminateSaveCopy(
                session: session,
                text: text,
                oldURL: oldURL,
                location: saveCopyLocation,
                result: result,
                retirement: retirement
            )
            throw MarkdownFileStoreError.writeRequiresReconciliation(destination, result)
        }

        completeDetachedSaveCopy(CompletedDetachedSaveCopy(
            session: session,
            text: text,
            oldURL: oldURL,
            retirement: retirement,
            binding: anchoredBinding,
            preparedImageAssetAuthority: preparedImageAssetAuthority,
            cleanupResult: cleanupResult
        ))
    }
}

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
private extension AppState {
    func bindCommittedSaveCopyAuthorityOrQuarantine(
        destinationAuthority: PreparedImageAssetDestinationAuthority,
        durableResult: WorkspaceDurableFileWrite,
        session: DocumentSession,
        text: String,
        oldURL: URL,
        location: WorkspaceFileSystemLocation,
        retirement: RetiredEditorDocumentSession?
    ) throws -> PreparedEditorImageAssetDocumentAuthority {
        do {
            return try destinationAuthority.bindWrittenDocument(
                expectedIdentity: durableResult.metadata.identity
            )
        } catch {
            let result = WorkspaceIndeterminateFileWrite(
                reason: (error as? WorkspaceAnchoredFileSystemError) ?? .namespaceChanged,
                preparedMetadata: durableResult.metadata,
                recoveryArtifact: durableResult.cleanupState
            )
            retainCommittedFileWriteCleanupNotice(
                durableResult,
                destinationURL: location.fileURL
            )
            quarantineIndeterminateSaveCopy(
                session: session,
                text: text,
                oldURL: oldURL,
                location: location,
                result: result,
                retirement: retirement
            )
            throw MarkdownFileStoreError.writeRequiresReconciliation(location.fileURL, result)
        }
    }

    func completeDetachedSaveCopy(_ completed: CompletedDetachedSaveCopy) {
        let destination = completed.binding.location.fileURL
        clearSessionState(
            for: completed.session,
            fallbackURL: completed.oldURL,
            removesEditorBindingRegistration: false
        )
        rehomeRetirement(
            completed.retirement,
            session: completed.session,
            from: completed.oldURL,
            to: destination
        )
        _ = advanceSessionLifecycle(for: completed.session)
        completed.session.markSaved(text: completed.text, url: destination)
        _ = clearWorkspaceMutationTextRecovery(for: completed.session)
        registry.setWarmSession(completed.session, at: destination)
        adoptAnchoredFileBinding(
            completed.binding,
            for: completed.session,
            preparedImageAssetAuthority: completed.preparedImageAssetAuthority,
            allowsImageAssetAuthorityBootstrap: true
        )
        lastKnownDiskHashes[destination] = Self.contentHash(completed.text)
        lastKnownDiskModificationDates[destination] = nil
        handleSessionAccess(url: destination, isDirty: false)
        // Rekey Find only once the retained binding names the destination: identity comes
        // from `sessionStateURL`, so notifying before `adoptAnchoredFileBinding` would
        // rebind Find to the *old* URL and never correct itself.
        notifyEditorFindDocumentIdentityDidRekey(inWindowsShowing: completed.session)
        rememberRecentItem(destination)
        restoreRecoveryPrompt(for: completed.session)
        finishRetiredEditorDocumentSessionIfPossible(for: completed.session)
        if let cleanupResult = completed.cleanupResult {
            presentCommittedFileWriteCleanup(cleanupResult, destinationURL: destination)
        }
        promoteNextWorkspaceMutationRecoverySessionIfNeeded()
    }

    func validatedRetirementForSaveCopy(
        session: DocumentSession,
        oldURL: URL
    ) throws -> RetiredEditorDocumentSession? {
        let retirement = retiredEditorDocumentSessions[oldURL]
        if let retirement {
            guard retirement.canonicalURL == oldURL,
                  retirement.session === session
            else {
                throw AppStateError.duplicateSessionOwnership(oldURL)
            }
            let liveInstallations = liveEditorDocumentBindingInstallations(for: session)
            guard retirement.awaitingInstallations == liveInstallations,
                  liveInstallations.allSatisfy({ installation in
                      retirement.bindingIDs.contains(installation.bindingID) &&
                          editorBindingInstallations[installation] === session &&
                          editorDocumentBindingSessions[installation.bindingID] === session
                  })
            else {
                throw AppStateError.invalidSessionIdentity(oldURL)
            }
        }
        if retiredEditorDocumentSessions.contains(where: { url, owner in
            !exactFileURLSpellingMatches(url, oldURL) && owner.session === session
        }) {
            throw AppStateError.duplicateSessionOwnership(oldURL)
        }
        return retirement
    }

    func rehomeRetirement(
        _ retirement: RetiredEditorDocumentSession?,
        session: DocumentSession,
        from oldURL: URL,
        to destination: URL
    ) {
        guard let retirement else { return }
        retiredEditorDocumentSessions[oldURL] = nil
        retiredEditorDocumentSessions[destination] = RetiredEditorDocumentSession(
            canonicalURL: destination,
            session: session,
            bindingIDs: retirement.bindingIDs,
            awaitingInstallations: retirement.awaitingInstallations,
            securityScopedAuthorityOwners: retirement.securityScopedAuthorityOwners
        )
    }
}

/// The authoritative Save Copy ownership inventory, shared with one-shot export
/// (`AppState+ExportDestinationOwnership.swift`).
@MainActor
extension AppState {
    /// `sourceSession` is the only session allowed an unavailable proof or exact missing-source
    /// recovery.
    func validateWorkspaceSaveCopyDestinationOwnership(
        at location: WorkspaceFileSystemLocation,
        excluding sourceSession: DocumentSession
    ) throws -> WorkspaceNoFollowFileTargetInspection {
        let inspection = try WorkspaceNoFollowFileInspector.inspectFileTarget(at: location)
        guard inspection.canonicalLocation == location else {
            // Keeping the request spelling as App state would split this session from the
            // scanner's descriptor-derived spelling after a case/normalization alias write.
            throw AppStateError.invalidSessionIdentity(location.fileURL)
        }

        let destinationIdentity: WorkspaceFileSystemIdentity? = switch inspection.state {
        case let .regular(identity): identity
        case .missing: nil
        }
        if isWorkspaceMutationRecoveryCandidate(location) {
            throw AppStateError.invalidSessionIdentity(location.fileURL)
        }
        try validateWorkspaceSaveCopyInventoryOwnership(
            destinationIdentity: destinationIdentity,
            refusalURL: location.fileURL,
            excluding: sourceSession,
            isExactDestination: { $0 == location },
            overlapsDestination: { retainedLocation in
                workspaceSaveCopyLocationsOverlap(
                    retainedLocation,
                    location,
                    parentIsCaseSensitive: inspection.parentIsCaseSensitive
                )
            }
        )
        return inspection
    }

    /// The Save Copy owner walk, independent of how the destination was inspected: Save Copy
    /// passes its anchored location, one-shot export its leaf-path inspection. `sourceSession`
    /// alone may hold an unavailable proof or recover its exact missing location; `nil` grants
    /// no exception.
    func validateWorkspaceSaveCopyInventoryOwnership(
        destinationIdentity: WorkspaceFileSystemIdentity?,
        refusalURL: URL,
        excluding sourceSession: DocumentSession?,
        isExactDestination: (WorkspaceFileSystemLocation) -> Bool,
        overlapsDestination: (WorkspaceFileSystemLocation) -> Bool
    ) throws {
        var inspectedSessions: Set<ObjectIdentifier> = []
        for candidate in workspaceSaveCopyOwnershipCandidates() {
            let sessionIdentity = ObjectIdentifier(candidate)
            guard inspectedSessions.insert(sessionIdentity).inserted else { continue }

            let binding = anchoredSessionFileBinding(for: candidate)
            let context = indeterminateSessionWriteContexts[sessionIdentity]
            let unanchoredProof: UnanchoredManagedSessionOwnershipProof? = if binding == nil,
                                                                              context == nil
            {
                unanchoredManagedSessionOwnershipProofs[sessionIdentity]
            } else {
                nil
            }
            let unanchoredProofValue: UnanchoredManagedSessionFileProof?
            switch unanchoredProof {
            case let .proven(proof):
                unanchoredProofValue = proof
            case .untitled:
                // An untitled window owns no file on disk and must never block
                // Save Copy, Save As, or Export in another window (BUG-03).
                unanchoredProofValue = nil
            case .unavailable:
                guard candidate === sourceSession else {
                    throw AppStateError.invalidSessionIdentity(refusalURL)
                }
                unanchoredProofValue = nil
            case .none:
                guard binding != nil || context != nil else {
                    throw AppStateError.invalidSessionIdentity(refusalURL)
                }
                unanchoredProofValue = nil
            }

            var retainedLocations: [WorkspaceFileSystemLocation] = []
            if let binding {
                retainedLocations.append(binding.location)
            }
            if let context {
                retainedLocations.append(context.location)
            }
            if let unanchoredProofValue {
                retainedLocations.append(contentsOf: unanchoredProofValue.retainedLocations)
            }
            let isExactMissingSourceRecovery = candidate === sourceSession &&
                destinationIdentity == nil &&
                retainedLocations.contains(where: isExactDestination)
            guard !isExactMissingSourceRecovery else { continue }

            let ownsDestinationByLocation = retainedLocations.contains(where: overlapsDestination)
            let ownsDestinationByIdentity = destinationIdentity.map { destinationIdentity in
                binding?.identity == destinationIdentity ||
                    indeterminateSessionWrites[sessionIdentity]?.preparedMetadata?.identity ==
                    destinationIdentity ||
                    unanchoredProofValue?.identity == destinationIdentity
            } == true
            if ownsDestinationByLocation || ownsDestinationByIdentity {
                throw AppStateError.invalidSessionIdentity(refusalURL)
            }
        }
    }

    func workspaceSaveCopyOwnershipCandidates() -> [DocumentSession] {
        registry.sessions(from: [
            .warmCache, .retired, .editorBindings, .editorInstallations, .mutationRecovery, .windowDocuments,
        ])
    }
}

@MainActor
extension AppState {
    func workspaceSaveCopyLocationsMayAlias(
        _ lhs: WorkspaceFileSystemLocation,
        _ rhs: WorkspaceFileSystemLocation,
        parentIsCaseSensitive: Bool
    ) -> Bool {
        if lhs.rootAuthority != rhs.rootAuthority {
            return workspaceSaveCopyFileURLsMayAlias(
                lhs.fileURL,
                rhs.fileURL,
                parentIsCaseSensitive: parentIsCaseSensitive
            )
        }
        let lhsKey = workspaceSaveCopyAliasKey(
            lhs.relativePath,
            parentIsCaseSensitive: parentIsCaseSensitive
        )
        let rhsKey = workspaceSaveCopyAliasKey(
            rhs.relativePath,
            parentIsCaseSensitive: parentIsCaseSensitive
        )
        return lhsKey.utf8.elementsEqual(rhsKey.utf8)
    }

    /// Save Copy must not turn an ancestor of another retained location into a regular file or
    /// publish below an owned path. Either shape can make the existing authority unreachable,
    /// so ownership uses the same component-bounded symmetric reservation as namespace moves.
    func workspaceSaveCopyLocationsOverlap(
        _ lhs: WorkspaceFileSystemLocation,
        _ rhs: WorkspaceFileSystemLocation,
        parentIsCaseSensitive: Bool
    ) -> Bool {
        if lhs.rootAuthority == rhs.rootAuthority {
            return workspaceSaveCopyPathsOverlap(
                lhs.relativePath,
                rhs.relativePath,
                parentIsCaseSensitive: parentIsCaseSensitive
            )
        }
        return workspaceSaveCopyPathsOverlap(
            lhs.fileURL.path(percentEncoded: false),
            rhs.fileURL.path(percentEncoded: false),
            parentIsCaseSensitive: parentIsCaseSensitive
        )
    }

    /// The component-bounded symmetric reservation on alias keys: two relative paths under one
    /// root authority, or two full paths when there is no common authority.
    func workspaceSaveCopyPathsOverlap(
        _ lhsPath: String,
        _ rhsPath: String,
        parentIsCaseSensitive: Bool
    ) -> Bool {
        let lhsKey = workspaceSaveCopyAliasKey(
            lhsPath,
            parentIsCaseSensitive: parentIsCaseSensitive
        )
        let rhsKey = workspaceSaveCopyAliasKey(
            rhsPath,
            parentIsCaseSensitive: parentIsCaseSensitive
        )
        return workspaceMutationRelativePathIsAffected(
            lhsKey,
            source: rhsKey,
            sourceIsDirectory: true
        ) || workspaceMutationRelativePathIsAffected(
            rhsKey,
            source: lhsKey,
            sourceIsDirectory: true
        )
    }

    func workspaceSaveCopyAliasKey(
        _ relativePath: String,
        parentIsCaseSensitive: Bool
    ) -> String {
        let canonicallyNormalized = relativePath.precomposedStringWithCanonicalMapping
        guard !parentIsCaseSensitive else { return canonicallyNormalized }
        return canonicallyNormalized
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    func workspaceSaveCopyFileURLsMayAlias(
        _ lhs: URL,
        _ rhs: URL,
        parentIsCaseSensitive: Bool
    ) -> Bool {
        let lhsKey = workspaceSaveCopyAliasKey(
            lhs.path(percentEncoded: false),
            parentIsCaseSensitive: parentIsCaseSensitive
        )
        let rhsKey = workspaceSaveCopyAliasKey(
            rhs.path(percentEncoded: false),
            parentIsCaseSensitive: parentIsCaseSensitive
        )
        return lhsKey.utf8.elementsEqual(rhsKey.utf8)
    }
}

@MainActor
private extension AppState {
    func workspaceSaveCopyExpectation(
        for session: DocumentSession,
        at location: WorkspaceFileSystemLocation,
        initialInspection: WorkspaceNoFollowFileTargetInspection?
    ) throws -> WorkspaceNoFollowFileWriteExpectation {
        let sessionIdentity = ObjectIdentifier(session)
        if let indeterminate = indeterminateSessionWrites[sessionIdentity] {
            guard indeterminateSessionWriteContexts[sessionIdentity]?.location == location,
                  case .missing = initialInspection?.state
            else {
                throw MarkdownFileStoreError.writeRequiresReconciliation(
                    location.fileURL,
                    indeterminate
                )
            }
            return .missing
        }
        guard let initialInspection else {
            throw WorkspaceAnchoredFileSystemError.unreadable
        }
        return switch initialInspection.state {
        case let .regular(identity): .existing(identity)
        case .missing: .missing
        }
    }

    func quarantineIndeterminateSaveCopy(
        session: DocumentSession,
        text: String,
        oldURL: URL,
        location: WorkspaceFileSystemLocation,
        result: WorkspaceIndeterminateFileWrite,
        retirement: RetiredEditorDocumentSession?
    ) {
        let context = IndeterminateSessionWriteContext(
            location: location,
            preparedSHA256Digest: WorkspaceSearchContentFingerprint(text: text).sha256Digest
        )
        let sessionIdentity = ObjectIdentifier(session)
        clearSessionState(
            for: session,
            fallbackURL: oldURL,
            removesEditorBindingRegistration: false
        )
        rehomeRetirement(
            retirement,
            session: session,
            from: oldURL,
            to: context.location.fileURL
        )
        _ = advanceSessionLifecycle(for: session)
        indeterminateSessionWrites[sessionIdentity] = result
        indeterminateSessionWriteContexts[sessionIdentity] = context
        registry.setWarmSession(session, at: context.location.fileURL)
        session.reset(
            text: text,
            url: context.location.fileURL,
            fileKind: session.fileKind,
            isDirty: true
        )
        handleSessionAccess(url: context.location.fileURL, isDirty: true)
        // Identity resolves through the retained indeterminate context, which is installed
        // above. Rekeying before that left Find bound to the pre-quarantine URL with no
        // second rebind, so every later find command targeted a document that no longer
        // owned this session's state.
        notifyEditorFindDocumentIdentityDidRekey(inWindowsShowing: session)
        cancelAutosave(for: session)
        refreshIndeterminateFileWriteReconciliation(for: session)
    }

    func workspaceSaveCopyLocation(
        for destinationURL: URL,
        session: DocumentSession
    ) throws -> WorkspaceFileSystemLocation {
        let sessionIdentity = ObjectIdentifier(session)
        if let indeterminate = indeterminateSessionWrites[sessionIdentity] {
            guard let context = indeterminateSessionWriteContexts[sessionIdentity],
                  exactFileURLSpellingMatches(destinationURL, context.location.fileURL),
                  WorkspaceNoFollowFileInspector.status(at: context.location) == .missing
            else {
                refreshIndeterminateFileWriteReconciliation(for: session)
                let reconciliationURL = indeterminateSessionWriteContexts[sessionIdentity]?
                    .location.fileURL ?? destinationURL
                throw MarkdownFileStoreError.writeRequiresReconciliation(
                    reconciliationURL,
                    indeterminate
                )
            }
            return context.location
        }
        return try workspaceSaveCopyLocation(for: destinationURL)
    }

    func workspaceSaveCopyLocation(
        for destinationURL: URL
    ) throws -> WorkspaceFileSystemLocation {
        guard let workspaceRootURL else {
            return try WorkspaceFileSystemLocation(fileURL: destinationURL)
        }
        if let rootAuthority = workspaceSearchRootAuthority,
           let relativePath = try? rootAuthority.relativePath(forFileURL: destinationURL)
        {
            guard workspaceInstalledCaptureGeneration == workspaceGeneration else {
                throw WorkspaceAnchoredFileSystemError.namespaceChanged
            }
            return try rootAuthority.location(relativePath: relativePath)
        }
        guard !Self.isDescendant(destinationURL, of: workspaceRootURL) else {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
        do {
            return try WorkspaceFileSystemLocation(fileURL: destinationURL)
        } catch {
            throw WorkspaceAnchoredFileSystemError.namespaceChanged
        }
    }
}
