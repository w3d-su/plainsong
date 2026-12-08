import Foundation
import WorkspaceKit

@MainActor
extension AppState {
    struct WorkspaceMutationBookmarkAuthority {
        let location: WorkspaceFileSystemLocation
        let bookmarkData: Data
        let displayURL: URL
    }

    struct RestoredMutationBookmarkAuthority {
        /// An authority that could not be restored: no location, bookmark or display URL.
        static let unavailable = RestoredMutationBookmarkAuthority(
            location: nil,
            refreshedBookmarkData: nil,
            displayURL: nil
        )

        let location: WorkspaceFileSystemLocation?
        let refreshedBookmarkData: Data?
        let displayURL: URL?
    }

    /// The child location is rooted in the resolved parent and keeps the exact leaf spelling.
    func captureWorkspaceMutationBookmarkAuthority(
        at destinationParentURL: URL,
        destinationLeafName: String,
        expectingParent parentExpectation: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceMutationBookmarkAuthority {
        try captureBookmark(at: destinationParentURL) { parentURL in
            standaloneWorkspaceMutationChildLocation(
                parentURL: parentURL,
                leafName: destinationLeafName,
                expectingParent: parentExpectation
            )
        }
    }

    func captureWorkspaceMutationItemBookmarkAuthority(
        at itemURL: URL,
        expecting expectation: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceMutationBookmarkAuthority {
        try captureBookmark(at: itemURL) { url in
            standaloneWorkspaceMutationLocation(at: url, expecting: expectation)
        }
    }

    private func captureBookmark(
        at url: URL,
        validating location: (URL) -> WorkspaceFileSystemLocation?
    ) throws -> WorkspaceMutationBookmarkAuthority {
        let data = try workspaceMutationBookmarkAccess.makeBookmark(for: url)
        guard let resolved = try resolveBookmark(data, validating: location) else {
            throw WorkspaceMutationOperationRecoveryError.invalidRecord(url)
        }
        return resolved.authority
    }

    func restoredWorkspaceMutationParentEntryAuthority(
        bookmarkData: Data?,
        recordedDisplayURL: URL?,
        leafName: String?,
        expectingParent parentExpectation: WorkspaceItemMutationExpectation
    ) -> RestoredMutationBookmarkAuthority {
        guard let leafName else { return .unavailable }
        return restoreBookmark(bookmarkData, recordedDisplayURL: recordedDisplayURL) { parentURL in
            standaloneWorkspaceMutationChildLocation(
                parentURL: parentURL,
                leafName: leafName,
                expectingParent: parentExpectation
            )
        }
    }

    func restoredWorkspaceMutationBookmarkAuthority(
        bookmarkData: Data?,
        recordedDisplayURL: URL?,
        expecting expectation: WorkspaceItemMutationExpectation
    ) -> RestoredMutationBookmarkAuthority {
        restoreBookmark(bookmarkData, recordedDisplayURL: recordedDisplayURL) { url in
            standaloneWorkspaceMutationLocation(at: url, expecting: expectation)
        }
    }

    private func restoreBookmark(
        _ bookmarkData: Data?,
        recordedDisplayURL: URL?,
        validating location: (URL) -> WorkspaceFileSystemLocation?
    ) -> RestoredMutationBookmarkAuthority {
        guard let bookmarkData,
              let resolved = try? resolveBookmark(bookmarkData, validating: location)
        else { return .unavailable }

        let authority = resolved.authority
        let needsWriteback = resolved.didRefresh || recordedDisplayURL != authority.displayURL
        return RestoredMutationBookmarkAuthority(
            location: authority.location,
            refreshedBookmarkData: needsWriteback ? authority.bookmarkData : nil,
            displayURL: authority.displayURL
        )
    }

    /// Validate the original resolution before refreshing, then validate the new resolution
    /// independently. A refresh can return the same bytes and still require journal writeback.
    private func resolveBookmark(
        _ bookmarkData: Data,
        validating locationForURL: (URL) -> WorkspaceFileSystemLocation?
    ) throws -> (authority: WorkspaceMutationBookmarkAuthority, didRefresh: Bool)? {
        var data = bookmarkData
        var resolution = try workspaceMutationBookmarkAccess.resolveBookmark(data)
        guard var location = locationForURL(resolution.fileURL) else { return nil }

        let didRefresh = resolution.isStale
        if didRefresh {
            data = try workspaceMutationBookmarkAccess.makeBookmark(for: resolution.fileURL)
            resolution = try workspaceMutationBookmarkAccess.resolveBookmark(data)
            guard !resolution.isStale, let refreshedLocation = locationForURL(resolution.fileURL) else {
                return nil
            }
            location = refreshedLocation
        }
        return (WorkspaceMutationBookmarkAuthority(
            location: location,
            bookmarkData: data,
            displayURL: resolution.fileURL
        ), didRefresh)
    }
}
