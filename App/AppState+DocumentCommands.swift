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
            && registry.table[session: id].externalReloadTask == nil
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
        } catch {
            present(error, title: "Could Not Create File")
            return
        }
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

    /// Runs every refusal `open` can raise before the chosen file is emptied. The save panel
    /// may name an existing file, and a close blocked by a conflict or a failed save must
    /// leave that file's bytes alone.
    func createEmptyFileAndOpen(at url: URL) throws {
        guard FileKind(url: url) != nil else { throw AppStateError.unsupportedFile(url) }
        try refuseWindowFileOpenIfNeeded()
        try validateWorkspaceMutationRecoveryStoresLoaded(at: url)
        let (target, expectation) = try SecurityScopedAccess.withAccess(to: url) {
            let inspection = try WorkspaceNoFollowFileInspector.inspectFileTarget(
                at: WorkspaceFileSystemLocation(fileURL: url)
            )
            // The chosen name can differ from an existing file's stored name in case or Unicode form.
            let target = inspection.canonicalLocation
            guard !isWorkspaceMutationRecoveryCandidate(target) else {
                throw AppStateError.invalidSessionIdentity(target.fileURL)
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
                refusalURL: target.fileURL,
                excluding: nil,
                isExactDestination: { _ in false },
                overlapsDestination: { retainedLocation in
                    workspaceSaveCopyLocationsOverlap(
                        retainedLocation,
                        target,
                        parentIsCaseSensitive: inspection.parentIsCaseSensitive
                    )
                }
            )
            return (target, expectation)
        }
        var write: WorkspaceDurableFileWrite?
        // A write that the volume refuses must leave the current document open.
        try closeWorkspaceForReplacement {
            switch try performAnchoredFileSave(text: "", at: target, expecting: expectation) {
            case let .committedAndDurable(result): write = result
            case let .notCommitted(result): throw notCommittedFileWriteError(result, destinationURL: target.fileURL)
            case let .committedButIndeterminate(result):
                throw MarkdownFileStoreError.writeRequiresReconciliation(target.fileURL, result)
            }
        }
        try open(url: target.fileURL, rememberAsLastOpened: true, preserveWorkspace: false)
        if let write { presentCommittedFileWriteCleanup(write, destinationURL: target.fileURL) }
    }

    func openFile() {
        do {
            try refuseWindowFileOpenIfNeeded()
            try validateWorkspaceMutationRecoveryStoresLoaded()
        } catch {
            present(error, title: "Could Not Open File")
            return
        }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        // `.folder` must be included: setting `allowedContentTypes` otherwise disables
        // directory selection in the panel even when `canChooseDirectories` is true,
        // so folder workspaces could not be chosen despite the message inviting it.
        panel.allowedContentTypes = Self.supportedContentTypes + [.folder]
        panel.directoryURL = preferences.defaultFolderURL
        panel.message = "Choose a Markdown or MDX file, or a folder workspace."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openExternalFile(url)
    }

    func openExternalFile(_ url: URL) {
        let target = KeyWindowRouter.shared.facadeForExternalOpen(fallback: self)
        guard target === self else {
            target.openExternalFile(url)
            return
        }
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
        // A missing original is the banner's Save Copy; one panel and one error title for both.
        if hasMissingFilePrompt(matching: url) {
            saveMissingFileCopy()
            return
        }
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

    /// Keeps `session` from autosaving while the Save As panel is open. The panel taking key
    /// status resigns the document window, and `KeyWindowRouter` turns that into an app-wide
    /// autosave flush that would otherwise write the unsaved text over the original, even if
    /// the user then cancels. A timer that fires meanwhile is skipped too, so a session still
    /// dirty when the panel closes gets its autosave rescheduled.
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

    /// The panel-free half of `saveAs()`, which tests drive directly.
    func saveCurrentDocumentAs(to destinationURL: URL) throws {
        let session = shownSession
        guard let oldURL = sessionStateURL(for: session) else { return }
        if hasMissingFilePrompt(matching: oldURL) {
            try saveDetachedCurrentDocument(to: destinationURL)
            return
        }
        try validateWorkspaceMutationRecoveryStoresLoaded(at: oldURL)
        try validateSaveAsSourceState(for: session, at: oldURL)
        // Choosing the current file (or another spelling of it) is a plain Save. Rehoming onto
        // the session's own file would fail the Save Copy owner walk.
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

    /// Termination refusals with no session. A visible home window comes forward. With no
    /// window, the workspace scene opens again and then shows the error.
    func presentOnHome(_ error: Error, title: String) {
        let visible = UserVisibleError(title: title, message: userVisibleDescription(for: error))
        if let home = KeyWindowRouter.shared.home(for: registry), KeyWindowRouter.shared.hasAttachedWindow(home) {
            home.windowState.presentedError = visible
            KeyWindowRouter.shared.focus(home.windowState)
            return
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

    /// The source-side refusals of `save(session:)`. Save As must not move a session away
    /// from a file whose disk state is still being arbitrated or written.
    private func validateSaveAsSourceState(for session: DocumentSession, at url: URL) throws {
        if let blockingError = saveBlockingError(
            for: session, at: url, requiresWriteAuthority: false, includesSaveAsPanel: false
        ) {
            throw blockingError
        }
    }

    /// Same spelling, or another spelling of the same directory entry: a regular file whose
    /// identity is the one the session's retained binding proves *and* whose canonical path is
    /// the session's (a case or normalization alias on this volume). A distinct hard link
    /// shares the identity but is a different entry, so it is a real Save As destination.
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
