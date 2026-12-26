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

        createNewFile(at: url)
    }
}

/// Capture the panel's choice before asking SwiftUI for a scene. Retain the parent
/// authority as well as the leaf version across the wait.
private struct NewFileDestination {
    let location: WorkspaceFileSystemLocation
    let expectation: WorkspaceNoFollowFileWriteExpectation

    init(_ url: URL) throws {
        do {
            location = try WorkspaceFileSystemLocation(fileURL: url)
            expectation = try WorkspaceNoFollowFileInspector.writeExpectation(at: location)
        } catch {
            throw MarkdownFileStoreError.unwritable(url)
        }
    }

    /// The physical file the write would replace, or `nil` when it creates one.
    var replacedIdentity: WorkspaceFileSystemIdentity? {
        switch expectation {
        case let .existing(identity), let .existingContent(identity, _): identity
        case .missing, .existingOrMissing: nil
        }
    }
}

@MainActor
extension AppState {
    /// New File's save-panel choice follows the Open rule (§5.2): an empty window takes the new
    /// file, otherwise a new window does. The file is emptied by the window that opens it, so a
    /// new window that never appears leaves its bytes alone.
    func createNewFile(at url: URL) {
        let errorTitle = "Could Not Create File"
        do {
            guard !isEmptyWorkspaceWindow,
                  WorkspaceWindowRequests.shared.canOpenNewWindow(for: registry)
            else {
                try createEmptyFileAndOpen(at: url)
                return
            }
            try validateNewFile(at: url)
            let destination = try NewFileDestination(url)
            try refuseNewFileOverUnsavedDocument(at: url, destination: destination)
            WorkspaceWindowRequests.shared.openNewWindow(
                on: registry,
                then: { [weak self] facade in
                    facade.performInRequestedWindow(origin: self, errorTitle: errorTitle) {
                        try facade.validateNewFile(at: url)
                        try facade.publishNewFile(at: url, destination: destination)
                    }
                },
                ifItNeverOpens: { [weak self] in
                    self?.present(AppStateError.newWindowDidNotOpen(url), title: errorTitle)
                }
            )
        } catch {
            present(error, title: errorTitle)
        }
    }

    /// Runs every refusal the open can raise before the chosen file is emptied. The save panel
    /// may name an existing file, and a close blocked by a conflict or a failed save must
    /// leave that file's bytes alone.
    func createEmptyFileAndOpen(at url: URL) throws {
        try validateNewFile(at: url)
        try publishNewFile(at: url, destination: NewFileDestination(url))
    }

    private func publishNewFile(at url: URL, destination: NewFileDestination) throws {
        // A document may have gained unsaved text while the window opened.
        try refuseNewFileOverUnsavedDocument(at: url, destination: destination)
        try closeWorkspaceForReplacement()
        // An alias of the parent may now point elsewhere. Never switch the panel's
        // authority or recapture the overwrite expectation in the receiving window.
        guard (try? WorkspaceFileSystemLocation(fileURL: url)) == destination.location else {
            throw MarkdownFileStoreError.changedIdentity(url)
        }
        let outcome = try performAnchoredFileSave(
            text: "", at: destination.location, expecting: destination.expectation
        )
        switch outcome {
        case let .committedAndDurable(result):
            presentCommittedFileWriteCleanup(result, destinationURL: url)
        case let .notCommitted(result):
            if result.artifactState == .none {
                switch result.reason {
                case .changedIdentity, .changedContent, .namespaceChanged, .missing, .unstable:
                    throw MarkdownFileStoreError.changedIdentity(url)
                default:
                    break
                }
            }
            throw notCommittedFileWriteError(result, destinationURL: url)
        case let .committedButIndeterminate(result):
            // No new document exists to adopt or retry an uncertain write.
            throw MarkdownFileStoreError.writeRequiresReconciliation(url, result)
        }
        try openInThisWindow(url)
    }

    private func validateNewFile(at url: URL) throws {
        guard FileKind(url: url) != nil else {
            throw AppStateError.unsupportedFile(url)
        }
        try refuseWindowFileOpenIfNeeded()
        try validateWorkspaceMutationRecoveryStoresLoaded(at: url)
        // WD1: replacing a file a window shows would overwrite its document on disk, so that
        // window comes forward instead and nothing is written.
        if let owner = windowShowingFile(at: url) {
            throw DocumentShownInAnotherWindow(fileURL: url, target: RegisteredWindowState(window: owner))
        }
    }

    /// Unsaved text for the chosen file would be written over the new empty file, or lost, so
    /// its document keeps the file under every spelling of the name. A saved document does not.
    private func refuseNewFileOverUnsavedDocument(at url: URL, destination: NewFileDestination) throws {
        guard unsavedSessionOwning(destination.location, identity: destination.replacedIdentity) == nil else {
            throw AppStateError.duplicateSessionOwnership(url)
        }
    }
}
