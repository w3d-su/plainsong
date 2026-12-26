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
    /// may name an existing file, and a close blocked by a conflict, ownership collision
    /// (including case/normalization aliases and hard links), or a failed save must leave that
    /// file's bytes alone.
    func createEmptyFileAndOpen(at url: URL) throws {
        guard FileKind(url: url) != nil else {
            throw AppStateError.unsupportedFile(url)
        }
        try refuseWindowFileOpenIfNeeded()
        try validateWorkspaceMutationRecoveryStoresLoaded(at: url)
        let (location, expectation) = try SecurityScopedAccess.withAccess(to: url) {
            let location = try WorkspaceFileSystemLocation(fileURL: url)
            let inspection = try WorkspaceNoFollowFileInspector.inspectFileTarget(at: location)
            guard inspection.canonicalLocation == location else {
                throw AppStateError.invalidSessionIdentity(location.fileURL)
            }
            if isWorkspaceMutationRecoveryCandidate(location) {
                throw AppStateError.invalidSessionIdentity(location.fileURL)
            }
            let destinationIdentity: WorkspaceFileSystemIdentity? = switch inspection.state {
            case let .regular(identity): identity
            case .missing: nil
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
            let expectation: WorkspaceNoFollowFileWriteExpectation = switch inspection.state {
            case let .regular(identity): .existing(identity)
            case .missing: .missing
            }
            return (location, expectation)
        }
        try closeWorkspaceForReplacement()
        let outcome = try performAnchoredFileSave(
            text: "",
            at: location,
            expecting: expectation
        )
        switch outcome {
        case .committedAndDurable:
            break
        case let .notCommitted(result):
            throw notCommittedFileWriteError(result, destinationURL: location.fileURL)
        case let .committedButIndeterminate(result):
            throw MarkdownFileStoreError.writeRequiresReconciliation(location.fileURL, result)
        }
        try open(url: location.fileURL, rememberAsLastOpened: true, preserveWorkspace: false)
    }
}
