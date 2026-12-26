import AppKit
import Foundation
import MarkdownCore
import UniformTypeIdentifiers
import WorkspaceKit

/// File › Open…, New, Save, Save As…, launch restoration, and error presentation.
@MainActor
extension AppState {
    static var supportedContentTypes: [UTType] {
        [UTType(filenameExtension: "md"), UTType(filenameExtension: "markdown"), UTType(filenameExtension: "mdx")]
            .compactMap { $0 }
    }

    var hasOpenDocument: Bool {
        shownSession.fileURL != nil
    }

    var windowTitle: String {
        workspaceRootURL?.lastPathComponent ?? shownSession.fileURL?.lastPathComponent ?? "Plainsong"
    }

    var previewAssetRootURL: URL? {
        workspaceRootURL
    }

    var canSave: Bool {
        guard let url = sessionStateURL(for: shownSession) else { return false }
        let id = ObjectIdentifier(shownSession)
        return !hasWorkspaceMutationRecoveryLoadFailure && !registry.isSaving
            && !registry.table[session: id].isSaveAsPanelOpen && !hasPendingEditorSource(for: shownSession)
            && registry.table[session: id].externalReloadTask == nil && registry.table[session: id]
            .externalDiskInspectionTask == nil
            && registry.table[session: id].indeterminateWrite == nil && !registry.table[session: id]
            .hasMutationWriteFence
            && !registry.table[session: id].hasIndeterminateMutation && !registry.table[url: url].isDetached
            && registry.table[url: url].pendingExternalText == nil && registry.table[url: url]
            .pendingExternalFileVersion == nil
            && !isSaveBlockedByWindowPrompt(at: url)
    }

    var canSaveAs: Bool {
        guard let url = sessionStateURL(for: shownSession) else { return false }
        return canSave || (hasMissingFilePrompt(matching: url) && !hasWorkspaceMutationRecoveryLoadFailure)
    }

    func restoreLastOpenedFileIfNeeded() {
        guard WindowOpenAdmission.admits(windowState), !registry.didAttemptRestore else { return }
        registry.didAttemptRestore = true
        restoreWorkspaceMutationOperationRecoveryIfNeeded()
        restoreWorkspaceMutationTextRecoveryIfNeeded()
        if let error = registry.workspaceMutationRecoveryLoadErrors.first {
            present(error, title: "Could Not Load Workspace Recovery")
            return
        }
        guard registry.workspaceMutationRecoveries.isEmpty,
              registry.pendingWorkspaceMutationOperationRecoveryRecords.isEmpty,
              registry.pendingWorkspaceMutationTextRecoveryRecords.isEmpty,
              !registry.table.sessions.values.contains(where: { $0.textRecoveryContext != nil }),
              registry.shouldRestoreLastOpenedFile, shownSession.fileURL == nil
        else { return }
        do {
            if let url = try registry.lastOpenedFileStore.restore() {
                try open(url: url, rememberAsLastOpened: false, preserveWorkspace: false)
            }
        } catch { present(error, title: "Could Not Reopen Last File") }
    }

    func newFile() {
        do {
            try refuseWindowFileOpenIfNeeded()
            try validateWorkspaceMutationRecoveryStoresLoaded()
        } catch { present(error, title: "Could Not Create File"); return }
        if let workspaceRootURL {
            let name = Self.untitledFileName(
                in: workspaceRootURL,
                fileExtension: preferences.defaultFileExtension.rawValue
            )
            createWorkspaceFile(named: name, inDirectoryID: nil)
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Untitled.\(preferences.defaultFileExtension.rawValue)"
            panel.allowedContentTypes = Self.supportedContentTypes
            panel.canCreateDirectories = true
            panel.directoryURL = preferences.defaultFolderURL
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do { try createEmptyFileAndOpen(at: url) } catch { present(error, title: "Could Not Create File") }
        }
    }

    static func untitledFileName(in directory: URL, fileExtension: String = "md") -> String {
        var candidate = "Untitled.\(fileExtension)"
        var counter = 2
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent(candidate).path) {
            candidate = "Untitled \(counter).\(fileExtension)"
            counter += 1
        }
        return candidate
    }

    func createEmptyFileAndOpen(at url: URL) throws {
        guard FileKind(url: url) != nil else { throw AppStateError.unsupportedFile(url) }
        try refuseWindowFileOpenIfNeeded()
        try validateWorkspaceMutationRecoveryStoresLoaded(at: url)
        let (location, expectation) = try SecurityScopedAccess.withAccess(to: url) {
            let location = try WorkspaceFileSystemLocation(fileURL: url)
            let inspection = try WorkspaceNoFollowFileInspector.inspectFileTarget(at: location)
            guard inspection.canonicalLocation == location, !isWorkspaceMutationRecoveryCandidate(location) else {
                throw AppStateError.invalidSessionIdentity(location.fileURL)
            }
            let destinationIdentity: WorkspaceFileSystemIdentity?
            let expectation: WorkspaceNoFollowFileWriteExpectation
            switch inspection.state {
            case let .regular(identity):
                destinationIdentity = identity
                expectation = .existing(identity)
            case .missing:
                destinationIdentity = nil
                expectation = .missing
            }
            try validateWorkspaceSaveCopyInventoryOwnership(
                destinationIdentity: destinationIdentity,
                refusalURL: location.fileURL,
                excluding: nil,
                isExactDestination: { _ in false },
                overlapsDestination: { retainedLocation in
                    workspaceSaveCopyLocationsOverlap(
                        retainedLocation,
                        location,
                        parentIsCaseSensitive: inspection.parentIsCaseSensitive
                    )
                }
            )
            return (location, expectation)
        }
        try closeWorkspaceForReplacement()
        switch try performAnchoredFileSave(text: "", at: location, expecting: expectation) {
        case .committedAndDurable: break
        case let .notCommitted(result): throw notCommittedFileWriteError(result, destinationURL: location.fileURL)
        case let .committedButIndeterminate(result): throw MarkdownFileStoreError.writeRequiresReconciliation(
                location.fileURL,
                result
            )
        }
        try open(url: location.fileURL, rememberAsLastOpened: true, preserveWorkspace: false)
    }

    func openFile() {
        do {
            try refuseWindowFileOpenIfNeeded()
            try validateWorkspaceMutationRecoveryStoresLoaded()
        } catch { present(error, title: "Could Not Open File"); return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = Self.supportedContentTypes + [.folder]
        panel.directoryURL = preferences.defaultFolderURL
        panel.message = "Choose a Markdown or MDX file, or a folder workspace."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openExternalFile(url)
    }

    func openExternalFile(_ url: URL) {
        let target = KeyWindowRouter.shared.facadeForExternalOpen(fallback: self)
        guard target === self else { target.openExternalFile(url); return }
        do { try open(url: url, rememberAsLastOpened: true, preserveWorkspace: false) } catch { present(
            error,
            title: "Could Not Open File"
        ) }
    }

    func save() {
        do { try saveCurrentDocument() } catch { present(error, title: "Could Not Save File") }
    }

    func saveAs() {
        guard canSaveAs, let url = sessionStateURL(for: shownSession) else { return }
        if hasMissingFilePrompt(matching: url) { saveMissingFileCopy(); return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = url.lastPathComponent
        panel.directoryURL = url.deletingLastPathComponent()
        panel.allowedContentTypes = Self.supportedContentTypes
        panel.canCreateDirectories = true
        let session = shownSession
        let destination = withSaveAsPanelAutosaveFence(for: session) { panel.runModal() == .OK ? panel.url : nil }
        guard let destination, shownSession === session else { return }
        do { try saveCurrentDocumentAs(to: destination) } catch { present(error, title: "Could Not Save File") }
    }

    func withSaveAsPanelAutosaveFence<Result>(for session: DocumentSession, _ body: () -> Result) -> Result {
        let id = ObjectIdentifier(session)
        let inserted = !registry.table[session: id].isSaveAsPanelOpen
        registry.table[session: id].isSaveAsPanelOpen = true
        defer {
            if inserted {
                registry.table[session: id].isSaveAsPanelOpen = false
                if session.isDirty { scheduleAutosave(for: session) }
            }
        }
        return body()
    }

    func saveCurrentDocumentAs(to destinationURL: URL) throws {
        let session = shownSession
        guard let oldURL = sessionStateURL(for: session) else { return }
        if hasMissingFilePrompt(matching: oldURL) { try saveDetachedCurrentDocument(to: destinationURL); return }
        try validateWorkspaceMutationRecoveryStoresLoaded(at: oldURL)
        try validateSaveAsSourceState(for: session, at: oldURL)
        if saveAsDestinationIsCurrentFile(destinationURL, session: session, oldURL: oldURL) {
            try save(session: session)
            return
        }
        try saveShownSessionCopy(from: oldURL, to: destinationURL)
    }

    func dismissError() {
        windowState.presentedError = nil
    }

    func present(_ error: Error, title: String) {
        let showWindow: (@MainActor () -> Void)? = if let conflict = error as? WorkspaceRootOpenConflict {
            {
                if let window = conflict.target.window {
                    KeyWindowRouter.shared.focus(window)
                }
            }
        } else {
            nil
        }
        windowState.presentedError = UserVisibleError(
            title: title,
            message: userVisibleDescription(for: error),
            showWindow: showWindow
        )
    }

    func present(_ error: Error, title: String, for session: DocumentSession, activatesWindow: Bool = false) {
        let visible = UserVisibleError(title: title, message: userVisibleDescription(for: error))
        let matching = registry.connectedWindows.filter { $0.shownSession === session }
        if let shown = matching.first(where: { KeyWindowRouter.shared.hasAttachedWindow($0) }) {
            shown.presentedError = visible
            if activatesWindow { KeyWindowRouter.shared.focus(shown) }
            return
        }
        if activatesWindow, WorkspaceSceneReopener.shared.reopenShowing(visible) { return }
        let window = matching.first ?? (KeyWindowRouter.shared.home(for: registry) ?? self).windowState
        window.presentedError = visible
        if activatesWindow { KeyWindowRouter.shared.focus(window) }
    }

    func presentOnHome(_ error: Error, title: String) {
        let visible = UserVisibleError(title: title, message: userVisibleDescription(for: error))
        if let home = KeyWindowRouter.shared.home(for: registry), KeyWindowRouter.shared.hasAttachedWindow(home) {
            home.windowState.presentedError = visible; KeyWindowRouter.shared.focus(home.windowState); return
        }
        if WorkspaceSceneReopener.shared.reopenShowing(visible) { return }
        present(error, title: title)
        KeyWindowRouter.shared.focus(windowState)
    }

    func refuseWindowFileOpenIfNeeded() throws {
        guard WindowOpenAdmission.admits(windowState) else { throw AppStateError.windowFileOpenRefused }
    }

    private func hasMissingFilePrompt(matching url: URL) -> Bool {
        windowState.missingFilePrompt.map { exactFileURLSpellingMatches($0.fileURL, url) } ?? false
    }

    func refreshIndeterminateFileWriteReconciliation(for session: DocumentSession) {
        let record = registry.table[session: ObjectIdentifier(session)]
        guard record.indeterminateWrite != nil, let context = record.indeterminateWriteContext else {
            for window in registry.connectedWindows where window.shownSession === session {
                window.indeterminateFileWriteReconciliationPrompt = nil
            }
            return
        }
        switch WorkspaceNoFollowFileInspector.status(at: context.location) {
        case .regular:
            reconcileRegularIndeterminateWrite(for: session, context: context)
        case .missing:
            let destination = context.location.fileURL
            registry.setDetached(true, for: destination)
            clearExternalChangeConflict(at: destination)
            registry.table[url: destination].lastKnownDiskHash = nil
            registry.table[url: destination].lastKnownDiskModificationDate = nil
            registry.sessionPolicy.updateDirtyState(for: destination, isDirty: true)
            cancelAutosave(for: session)
            for window in registry.connectedWindows where window.shownSession === session {
                window.indeterminateFileWriteReconciliationPrompt = nil
                window.externalChangePrompt = nil
                window.missingFilePrompt = MissingFilePrompt(fileURL: destination)
            }
        case .symbolicLink:
            exposeUnavailableIndeterminateFileWrite(for: session, context: context, state: .symbolicLink)
        case .notRegularFile:
            exposeUnavailableIndeterminateFileWrite(for: session, context: context, state: .notRegularFile)
        case .unreadable:
            exposeUnavailableIndeterminateFileWrite(for: session, context: context, state: .unreadable)
        }
    }

    private func reconcileRegularIndeterminateWrite(
        for session: DocumentSession, context: IndeterminateSessionWriteContext
    ) {
        do {
            let preparedRead = try prepareEditorImageAssetDocumentRead(
                fileStore: registry.fileStore, at: context.location
            )
            let observed = preparedRead.result
            let destination = context.location.fileURL
            cancelAutosave(for: session)
            registry.setDetached(false, for: destination)
            registry.setPendingExternalText(observed.file.text, for: destination)
            registry.setPendingExternalFileVersion(
                ObservedRetainedFileVersion(
                    location: context.location, result: observed,
                    preparedImageAssetAuthority: preparedRead.preparedAuthority
                ),
                for: destination
            )
            registry.table[url: destination].lastKnownDiskHash = Self.contentHash(observed.file.text)
            registry.table[url: destination].lastKnownDiskModificationDate = nil
            for window in registry.connectedWindows where window.shownSession === session {
                window.indeterminateFileWriteReconciliationPrompt = nil
                window.missingFilePrompt = nil
                window.externalChangePrompt = ExternalChangePrompt(fileURL: destination)
            }
        } catch {
            exposeUnavailableIndeterminateFileWrite(for: session, context: context, state: .unreadable)
        }
    }

    private func exposeUnavailableIndeterminateFileWrite(
        for session: DocumentSession, context: IndeterminateSessionWriteContext,
        state: IndeterminateFileWriteReconciliationState
    ) {
        cancelAutosave(for: session)
        for window in registry.connectedWindows where window.shownSession === session {
            window.externalChangePrompt = nil
            window.missingFilePrompt = nil
            window.indeterminateFileWriteReconciliationPrompt = IndeterminateFileWriteReconciliationPrompt(
                fileURL: context.location.fileURL, state: state
            )
        }
    }

    private func validateSaveAsSourceState(for session: DocumentSession, at url: URL) throws {
        if let blockingError = saveBlockingError(
            for: session, at: url, requiresWriteAuthority: false, includesSaveAsPanel: false
        ) {
            throw blockingError
        }
    }

    private func saveAsDestinationIsCurrentFile(_ destinationURL: URL, session: DocumentSession, oldURL: URL) -> Bool {
        if exactFileURLSpellingMatches(destinationURL, oldURL) { return true }
        let id = ObjectIdentifier(session)
        let retainedIdentity: WorkspaceFileSystemIdentity? =
            if let binding = anchoredSessionFileBinding(for: session) {
                binding.identity
            } else if case let .proven(proof)? = registry.table[session: id].unanchoredOwnershipProof {
                proof.identity
            } else {
                nil
            }
        guard let retainedIdentity,
              let location = try? WorkspaceFileSystemLocation(fileURL: destinationURL),
              let inspection = try? WorkspaceNoFollowFileInspector.inspectFileTarget(at: location),
              case let .regular(destinationIdentity) = inspection.state,
              destinationIdentity == retainedIdentity
        else { return false }
        return exactFileURLSpellingMatches(inspection.canonicalLocation.fileURL, oldURL)
            || workspaceSaveCopyFileURLsMayAlias(
                destinationURL,
                oldURL,
                parentIsCaseSensitive: inspection.parentIsCaseSensitive
            )
    }

    private func userVisibleDescription(for error: Error) -> String {
        guard case let MarkdownFileStoreError.writeRequiresReconciliation(url, result) = error else {
            return error.localizedDescription
        }
        let base = "\(url.lastPathComponent) may already contain the new bytes and must be reconciled."
        return switch result.recoveryArtifact {
        case .none: base
        case let .retained(loc): "\(base) A recovery artifact was retained at \(loc.fileURL.path)."
        case let .removalIndeterminate(loc):
            "\(base) Removal of the recovery artifact at \(loc.fileURL.path) could not be confirmed."
        }
    }
}
