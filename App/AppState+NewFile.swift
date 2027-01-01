import AppKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    /// File > New (⌘N). In a workspace, creates a deduplicated `Untitled.md` at the
    /// workspace root and opens it; in single-file mode, asks for a location first.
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
            newFileViaSavePanel()
        }
    }

    static func untitledFileName(in directory: URL, fileExtension: String = "md") -> String {
        let base = "Untitled"
        var candidate = "\(base).\(fileExtension)"
        var counter = 2

        while FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(candidate).path
        ) {
            candidate = "\(base) \(counter).\(fileExtension)"
            counter += 1
        }

        return candidate
    }
}

private extension AppState {
    func newFileViaSavePanel() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Untitled.\(preferences.defaultFileExtension.rawValue)"
        panel.allowedContentTypes = Self.supportedContentTypes
        panel.canCreateDirectories = true
        panel.directoryURL = preferences.defaultFolderURL

        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            try createEmptyFileAndOpen(at: url)
        } catch {
            present(error, title: "Could Not Create File")
        }
    }
}

@MainActor
extension AppState {
    /// Runs every refusal `open` can raise before the chosen file is emptied. The save panel
    /// may name an existing file, and a close blocked by a conflict or a failed save must
    /// leave that file's bytes alone.
    func createEmptyFileAndOpen(at url: URL) throws {
        guard FileKind(url: url) != nil else {
            throw AppStateError.unsupportedFile(url)
        }
        try refuseWindowFileOpenIfNeeded()
        try validateWorkspaceMutationRecoveryStoresLoaded(at: url)
        // Unsaved text for the chosen file would be written over the new empty file, or lost.
        if let owner = try unsavedSession(owning: url) {
            throw owner.isDirty
                ? AppStateError.duplicateSessionOwnership(url)
                : AppStateError.pendingEditorSource(url)
        }
        try closeWorkspaceForReplacement()
        try SecurityScopedAccess.withAccess(to: url) {
            try Data().write(to: url, options: [.atomic])
        }
        try open(url: url, rememberAsLastOpened: true, preserveWorkspace: false)
    }
}

@MainActor
private extension AppState {
    /// The document whose unsaved text belongs to the file that `url` names. The save panel can
    /// name it in another letter case, in another Unicode form or through an alias of its folder.
    func unsavedSession(owning url: URL) throws -> DocumentSession? {
        // `open` needs the same location, so a folder that refuses it must fail before the write.
        guard let chosen = try? WorkspaceFileSystemLocation(fileURL: url) else {
            throw MarkdownFileStoreError.unwritable(url)
        }
        let parentIsCaseSensitive =
            (try? WorkspaceNoFollowItemInspector.parentIsCaseSensitive(of: chosen)) ?? false
        let replacedIdentity: WorkspaceFileSystemIdentity? =
            if case let .regular(identity) = WorkspaceNoFollowFileInspector.status(at: chosen) { identity } else { nil }

        return workspaceSaveCopyOwnershipCandidates().first { session in
            // Text that an input method is composing has not reached the document yet.
            guard session.isDirty || hasPendingEditorSource(for: session) else { return false }
            if let replacedIdentity, retainedFileIdentity(of: session) == replacedIdentity { return true }
            guard let ownedURL = sessionStateURL(for: session) else { return false }
            // Without a retained location the URL may still name its folder through an alias.
            let location = retainedManagedSessionLocation(for: session)
                ?? (try? WorkspaceFileSystemLocation(fileURL: ownedURL))
            return workspaceSaveCopyFileURLsMayAlias(
                location?.fileURL ?? ownedURL,
                chosen.fileURL,
                parentIsCaseSensitive: parentIsCaseSensitive
            )
        }
    }

    func retainedFileIdentity(of session: DocumentSession) -> WorkspaceFileSystemIdentity? {
        if let binding = anchoredSessionFileBinding(for: session) { return binding.identity }
        guard case let .proven(proof)? = unanchoredManagedSessionOwnershipProofs[ObjectIdentifier(session)] else {
            return nil
        }
        return proof.identity
    }
}
