import Foundation
import WorkspaceKit

enum WorkspaceMutationExactExpectationState: Equatable {
    case expected, missing, different, indeterminate
}

struct WorkspaceMutationBookmarkResolution {
    let fileURL: URL
    let isStale: Bool
}

protocol WorkspaceMutationBookmarkAccessing {
    func makeBookmark(for fileURL: URL) throws -> Data
    func resolveBookmark(_ bookmarkData: Data) throws -> WorkspaceMutationBookmarkResolution
}

struct ProductionMutationBookmarkAccess: WorkspaceMutationBookmarkAccessing {
    func makeBookmark(for fileURL: URL) throws -> Data {
        try SecurityScopedAccess.withAccess(to: fileURL) {
            try fileURL.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        }
    }

    func resolveBookmark(_ bookmarkData: Data) throws -> WorkspaceMutationBookmarkResolution {
        var isStale = false
        let fileURL = try URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        return WorkspaceMutationBookmarkResolution(fileURL: fileURL, isStale: isStale)
    }
}

typealias ReportedTrashBookmarkResolution = WorkspaceMutationBookmarkResolution
typealias ReportedTrashBookmarkAccessing = WorkspaceMutationBookmarkAccessing
typealias ProductionReportedTrashBookmarkAccess = ProductionMutationBookmarkAccess

enum WorkspaceMutationOperationRecoveryError: LocalizedError {
    case invalidRecord(URL)
    case rootAuthorityChanged(URL)
    case rootBookmarkUnavailable(URL)
    case textRecoveryUnavailable(URL)

    var errorDescription: String? {
        switch self {
        case let .invalidRecord(url):
            "The saved recovery information for \(url.lastPathComponent) is invalid."
        case let .rootAuthorityChanged(url):
            "The workspace containing \(url.lastPathComponent) no longer matches the saved recovery authority."
        case let .rootBookmarkUnavailable(url):
            "The workspace containing \(url.lastPathComponent) could not be reopened from its saved recovery bookmark."
        case let .textRecoveryUnavailable(url):
            "The newest editor recovery for \(url.lastPathComponent) could not be loaded safely."
        }
    }
}

@MainActor
extension AppState {
    var workspaceMutationBookmarkAccess: any WorkspaceMutationBookmarkAccessing {
        reportedTrashBookmarkAccess
    }

    struct WorkspaceMutationBookmarkAuthority {
        let location: WorkspaceFileSystemLocation
        let bookmarkData: Data
        let displayURL: URL
    }

    struct RestoredMutationBookmarkAuthority {
        static let unavailable = Self(location: nil, refreshedBookmarkData: nil, displayURL: nil)
        let location: WorkspaceFileSystemLocation?
        let refreshedBookmarkData: Data?
        let displayURL: URL?
    }

    struct RestoredRecoveryAuthorities {
        var creationDestinationParentLocation: WorkspaceFileSystemLocation?
        var creationCreatedItemLocation: WorkspaceFileSystemLocation?
        var sourceParentLocation: WorkspaceFileSystemLocation?
        var destinationParentLocation: WorkspaceFileSystemLocation?
        var relocatedItemLocation: WorkspaceFileSystemLocation?
        var trashExpectedItemLocation: WorkspaceFileSystemLocation?
        var trashSourceParentLocation: WorkspaceFileSystemLocation?
        var reportedTrashLocation: WorkspaceFileSystemLocation?
        var reportedTrashDisplayURL: URL?
    }

    func captureWorkspaceMutationParentAuthority(
        for location: WorkspaceFileSystemLocation,
        expecting parentExpectation: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceMutationBookmarkAuthority {
        try SecurityScopedAccess.withAccess(to: location.securityScopedURL) {
            let standalone = try WorkspaceFileSystemLocation(fileURL: location.fileURL)
            return try captureWorkspaceMutationBookmarkAuthority(
                at: standalone.rootAuthority.canonicalRootURL,
                destinationLeafName: standalone.relativePath,
                expectingParent: parentExpectation
            )
        }
    }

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

    /// Unified bookmark restoration across Creation, Relocation, and Trash payloads: resolves
    /// every durable slot once, refreshes stale bookmarks back into the payload, and returns
    /// the refreshed record + runtime authority locations.
    func restoreRecordBookmarkLocators(
        _ record: WorkspaceMutationOperationRecoveryRecord
    ) -> (
        record: WorkspaceMutationOperationRecoveryRecord,
        authorities: RestoredRecoveryAuthorities,
        didUpdate: Bool
    ) {
        var authorities = RestoredRecoveryAuthorities()
        var didUpdate = false
        var updatedPayload = record.payload

        func applyRefresh(
            _ result: RestoredMutationBookmarkAuthority,
            bookmark: inout Data?,
            displayURL: inout URL?
        ) {
            guard let refreshed = result.refreshedBookmarkData, let url = result.displayURL else { return }
            bookmark = refreshed
            displayURL = url
            didUpdate = true
        }

        func restoreParent(
            bookmark: inout Data?,
            displayURL: inout URL?,
            leafName: String?,
            expectation: WorkspaceMutationOperationRecoveryRecord.Expectation,
            authorityExpectation: inout WorkspaceMutationOperationRecoveryRecord.Expectation?
        ) -> WorkspaceFileSystemLocation? {
            let parent = restoredWorkspaceMutationParentEntryAuthority(
                bookmarkData: bookmark, recordedDisplayURL: displayURL,
                leafName: leafName, expectingParent: expectation.runtimeValue
            )
            if leafName != nil {
                applyRefresh(parent, bookmark: &bookmark, displayURL: &displayURL)
                if parent.refreshedBookmarkData != nil { authorityExpectation = expectation }
            }
            return parent.location
        }

        func restoreItem(
            bookmark: inout Data?,
            displayURL: inout URL?,
            expectation: WorkspaceItemMutationExpectation
        ) -> RestoredMutationBookmarkAuthority {
            let item = restoredWorkspaceMutationBookmarkAuthority(
                bookmarkData: bookmark, recordedDisplayURL: displayURL, expecting: expectation
            )
            applyRefresh(item, bookmark: &bookmark, displayURL: &displayURL)
            return item
        }

        switch updatedPayload {
        case var .creation(c):
            if let exp = c.destinationLocatorParentExpectation {
                authorities.creationDestinationParentLocation = restoreParent(
                    bookmark: &c.destinationParentBookmarkData, displayURL: &c.destinationParentDisplayURL,
                    leafName: c.destinationLeafName, expectation: exp,
                    authorityExpectation: &c.destinationParentAuthorityExpectation
                )
            }
            if let exp = c.expectedCreatedItem ?? c.recoveryExpectation {
                authorities.creationCreatedItemLocation = restoreItem(
                    bookmark: &c.createdItemBookmarkData, displayURL: &c.createdItemDisplayURL,
                    expectation: exp.runtimeValue
                ).location
            }
            updatedPayload = .creation(c)

        case var .relocation(r):
            authorities.sourceParentLocation = restoreParent(
                bookmark: &r.sourceParentBookmarkData, displayURL: &r.sourceParentDisplayURL,
                leafName: r.sourceLeafName, expectation: r.sourceLocatorParentExpectation,
                authorityExpectation: &r.sourceParentAuthorityExpectation
            )
            authorities.destinationParentLocation = restoreParent(
                bookmark: &r.destinationParentBookmarkData, displayURL: &r.destinationParentDisplayURL,
                leafName: r.destinationLeafName, expectation: r.destinationLocatorParentExpectation,
                authorityExpectation: &r.destinationParentAuthorityExpectation
            )
            authorities.relocatedItemLocation = restoreItem(
                bookmark: &r.relocatedItemBookmarkData, displayURL: &r.relocatedItemDisplayURL,
                expectation: r.expectation.runtimeValue
            ).location
            updatedPayload = .relocation(r)

        case var .trash(t):
            authorities.trashSourceParentLocation = restoreParent(
                bookmark: &t.sourceParentBookmarkData, displayURL: &t.sourceParentDisplayURL,
                leafName: t.sourceLeafName, expectation: t.sourceLocatorParentExpectation,
                authorityExpectation: &t.sourceParentAuthorityExpectation
            )
            authorities.trashExpectedItemLocation = restoreItem(
                bookmark: &t.expectedItemBookmarkData, displayURL: &t.expectedItemDisplayURL,
                expectation: t.expectation.runtimeValue
            ).location
            let reported = restoreItem(
                bookmark: &t.reportedTrashBookmarkData, displayURL: &t.reportedTrashURL,
                expectation: t.expectation.runtimeValue
            )
            authorities.reportedTrashLocation = reported.location
            authorities.reportedTrashDisplayURL = reported.displayURL
            updatedPayload = .trash(t)
        }

        let updatedRecord = didUpdate
            ? record.replacingPayload(updatedPayload, textRecoveryRecords: record.textRecoveryRecords)
            : record
        return (updatedRecord, authorities, didUpdate)
    }

    func standaloneWorkspaceMutationLocation(
        at fileURL: URL,
        expecting expectation: WorkspaceItemMutationExpectation
    ) -> WorkspaceFileSystemLocation? {
        try? SecurityScopedAccess.withAccess(to: fileURL) {
            let location = try WorkspaceFileSystemLocation(fileURL: fileURL)
            guard workspaceMutationExactExpectationState(
                at: location,
                expecting: expectation,
                parentExpectation: nil
            ) == .expected else {
                throw WorkspaceMutationOperationRecoveryError.invalidRecord(fileURL)
            }
            return location
        }
    }

    func standaloneWorkspaceMutationChildLocation(
        parentURL: URL,
        leafName: String,
        expectingParent parentExpectation: WorkspaceItemMutationExpectation
    ) -> WorkspaceFileSystemLocation? {
        guard !leafName.isEmpty, leafName != ".", leafName != "..",
              !leafName.contains("/"), !leafName.utf8.contains(0)
        else { return nil }
        return try? SecurityScopedAccess.withAccess(to: parentURL) {
            let parentAuthority = try WorkspaceFileSystemRootAuthority(
                rootURL: parentURL,
                securityScopedURL: parentURL
            )
            guard parentAuthority.directoryMutationExpectation == parentExpectation else {
                throw WorkspaceMutationOperationRecoveryError.invalidRecord(parentURL)
            }
            return try parentAuthority.location(relativePath: leafName)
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
        return (
            WorkspaceMutationBookmarkAuthority(location: location, bookmarkData: data, displayURL: resolution.fileURL),
            didRefresh
        )
    }

    func relocationExpectationStateIsClear(_ state: WorkspaceMutationExactExpectationState) -> Bool {
        state == .missing || state == .different
    }

    func workspaceMutationExactExpectationState(
        at location: WorkspaceFileSystemLocation,
        expecting expectation: WorkspaceItemMutationExpectation,
        parentExpectation: WorkspaceItemMutationExpectation?
    ) -> WorkspaceMutationExactExpectationState {
        if let parentExpectation {
            guard (try? WorkspaceNoFollowItemInspector.inspectParent(of: location)) == parentExpectation else {
                return .indeterminate
            }
        }
        do {
            return try WorkspaceNoFollowItemInspector.inspectExact(at: location) == expectation ? .expected : .different
        } catch WorkspaceAnchoredFileSystemError.missing {
            return .missing
        } catch {
            return .indeterminate
        }
    }

    func workspaceMutationExactEntryAddressMatches(
        _ lhs: WorkspaceFileSystemLocation,
        _ rhs: WorkspaceFileSystemLocation
    ) -> Bool {
        guard let lhsLeaf = exactRelativePathComponents(lhs.relativePath).last,
              let rhsLeaf = exactRelativePathComponents(rhs.relativePath).last,
              lhsLeaf.utf8.elementsEqual(rhsLeaf.utf8),
              let lhsParent = try? WorkspaceNoFollowItemInspector.inspectParent(of: lhs),
              let rhsParent = try? WorkspaceNoFollowItemInspector.inspectParent(of: rhs)
        else { return false }
        return lhsParent == rhsParent
    }
}
