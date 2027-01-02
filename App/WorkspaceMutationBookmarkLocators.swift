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
                options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil
            )
        }
    }

    func resolveBookmark(_ bookmarkData: Data) throws -> WorkspaceMutationBookmarkResolution {
        var isStale = false
        let fileURL = try URL(
            resolvingBookmarkData: bookmarkData, options: [.withSecurityScope],
            relativeTo: nil, bookmarkDataIsStale: &isStale
        )
        return WorkspaceMutationBookmarkResolution(fileURL: fileURL, isStale: isStale)
    }
}

// Keep the existing AppState injection surface source-compatible while the bookmark service is
// shared by Trash and relocation recovery.
typealias ReportedTrashBookmarkResolution = WorkspaceMutationBookmarkResolution
typealias ReportedTrashBookmarkAccessing = WorkspaceMutationBookmarkAccessing
typealias ProductionReportedTrashBookmarkAccess = ProductionMutationBookmarkAccess

enum WorkspaceMutationOperationRecoveryError: LocalizedError {
    case invalidRecord(URL), rootAuthorityChanged(URL), rootBookmarkUnavailable(URL), textRecoveryUnavailable(URL)

    var errorDescription: String? {
        switch self {
        case let .invalidRecord(url): "The saved recovery information for \(url.lastPathComponent) is invalid."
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
        registry.reportedTrashBookmarkAccess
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
        for location: WorkspaceFileSystemLocation, expecting parentExpectation: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceMutationBookmarkAuthority {
        try SecurityScopedAccess.withAccess(to: location.securityScopedURL) {
            let standalone = try WorkspaceFileSystemLocation(fileURL: location.fileURL)
            return try captureWorkspaceMutationBookmarkAuthority(
                at: standalone.rootAuthority.canonicalRootURL,
                destinationLeafName: standalone.relativePath, expectingParent: parentExpectation
            )
        }
    }

    /// The child location is rooted in the resolved parent and keeps the exact leaf spelling.
    func captureWorkspaceMutationBookmarkAuthority(
        at destinationParentURL: URL, destinationLeafName: String,
        expectingParent parentExpectation: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceMutationBookmarkAuthority {
        try captureBookmark(at: destinationParentURL) {
            standaloneWorkspaceMutationChildLocation(
                parentURL: $0, leafName: destinationLeafName, expectingParent: parentExpectation
            )
        }
    }

    func captureWorkspaceMutationItemBookmarkAuthority(
        at itemURL: URL, expecting expectation: WorkspaceItemMutationExpectation
    ) throws -> WorkspaceMutationBookmarkAuthority {
        try captureBookmark(at: itemURL) { standaloneWorkspaceMutationLocation(at: $0, expecting: expectation) }
    }

    func restoredWorkspaceMutationParentEntryAuthority(
        bookmarkData: Data?, recordedDisplayURL: URL?, leafName: String?,
        expectingParent parentExpectation: WorkspaceItemMutationExpectation
    ) -> RestoredMutationBookmarkAuthority {
        guard let leafName else { return .unavailable }
        return restoreBookmark(bookmarkData, recordedDisplayURL: recordedDisplayURL) {
            standaloneWorkspaceMutationChildLocation(
                parentURL: $0, leafName: leafName, expectingParent: parentExpectation
            )
        }
    }

    func restoredWorkspaceMutationBookmarkAuthority(
        bookmarkData: Data?, recordedDisplayURL: URL?, expecting expectation: WorkspaceItemMutationExpectation
    ) -> RestoredMutationBookmarkAuthority {
        restoreBookmark(bookmarkData, recordedDisplayURL: recordedDisplayURL) {
            standaloneWorkspaceMutationLocation(at: $0, expecting: expectation)
        }
    }

    struct RestoredRecordBookmarkLocators {
        let record: WorkspaceMutationOperationRecoveryRecord
        let authorities: RestoredRecoveryAuthorities
        let didUpdate: Bool
    }

    func restoreRecordBookmarkLocators(
        _ record: WorkspaceMutationOperationRecoveryRecord
    ) -> RestoredRecordBookmarkLocators {
        var authorities = RestoredRecoveryAuthorities()
        var didUpdate = false
        var updatedPayload = record.payload

        switch updatedPayload {
        case var .creation(creation):
            restoreCreationLocators(&creation, authorities: &authorities, didUpdate: &didUpdate)
            updatedPayload = .creation(creation)
        case var .relocation(relocation):
            restoreRelocationLocators(&relocation, authorities: &authorities, didUpdate: &didUpdate)
            updatedPayload = .relocation(relocation)
        case var .trash(trash):
            restoreTrashLocators(&trash, authorities: &authorities, didUpdate: &didUpdate)
            updatedPayload = .trash(trash)
        }
        let updatedRecord = didUpdate
            ? record.replacingPayload(updatedPayload, textRecoveryRecords: record.textRecoveryRecords) : record
        return RestoredRecordBookmarkLocators(record: updatedRecord, authorities: authorities, didUpdate: didUpdate)
    }

    private func restoreCreationLocators(
        _ creation: inout WorkspaceMutationOperationRecoveryRecord.Creation,
        authorities: inout RestoredRecoveryAuthorities,
        didUpdate: inout Bool
    ) {
        if let exp = creation.destinationLocatorParentExpectation {
            authorities.creationDestinationParentLocation = restoreParentLocator(
                bookmark: &creation.destinationParentBookmarkData,
                displayURL: &creation.destinationParentDisplayURL,
                leafName: creation.destinationLeafName, expectation: exp,
                authorityExpectation: &creation.destinationParentAuthorityExpectation, didUpdate: &didUpdate
            )
        }
        if let exp = creation.expectedCreatedItem ?? creation.recoveryExpectation {
            authorities.creationCreatedItemLocation = restoreItemLocator(
                bookmark: &creation.createdItemBookmarkData, displayURL: &creation.createdItemDisplayURL,
                expectation: exp.runtimeValue, didUpdate: &didUpdate
            ).location
        }
    }

    private func restoreRelocationLocators(
        _ relocation: inout WorkspaceMutationOperationRecoveryRecord.Relocation,
        authorities: inout RestoredRecoveryAuthorities,
        didUpdate: inout Bool
    ) {
        authorities.sourceParentLocation = restoreParentLocator(
            bookmark: &relocation.sourceParentBookmarkData, displayURL: &relocation.sourceParentDisplayURL,
            leafName: relocation.sourceLeafName, expectation: relocation.sourceLocatorParentExpectation,
            authorityExpectation: &relocation.sourceParentAuthorityExpectation, didUpdate: &didUpdate
        )
        authorities.destinationParentLocation = restoreParentLocator(
            bookmark: &relocation.destinationParentBookmarkData,
            displayURL: &relocation.destinationParentDisplayURL,
            leafName: relocation.destinationLeafName, expectation: relocation.destinationLocatorParentExpectation,
            authorityExpectation: &relocation.destinationParentAuthorityExpectation, didUpdate: &didUpdate
        )
        authorities.relocatedItemLocation = restoreItemLocator(
            bookmark: &relocation.relocatedItemBookmarkData, displayURL: &relocation.relocatedItemDisplayURL,
            expectation: relocation.expectation.runtimeValue, didUpdate: &didUpdate
        ).location
    }

    private func restoreTrashLocators(
        _ trash: inout WorkspaceMutationOperationRecoveryRecord.Trash,
        authorities: inout RestoredRecoveryAuthorities,
        didUpdate: inout Bool
    ) {
        authorities.trashSourceParentLocation = restoreParentLocator(
            bookmark: &trash.sourceParentBookmarkData, displayURL: &trash.sourceParentDisplayURL,
            leafName: trash.sourceLeafName, expectation: trash.sourceLocatorParentExpectation,
            authorityExpectation: &trash.sourceParentAuthorityExpectation, didUpdate: &didUpdate
        )
        authorities.trashExpectedItemLocation = restoreItemLocator(
            bookmark: &trash.expectedItemBookmarkData, displayURL: &trash.expectedItemDisplayURL,
            expectation: trash.expectation.runtimeValue, didUpdate: &didUpdate
        ).location
        let reported = restoreItemLocator(
            bookmark: &trash.reportedTrashBookmarkData, displayURL: &trash.reportedTrashURL,
            expectation: trash.expectation.runtimeValue, didUpdate: &didUpdate
        )
        authorities.reportedTrashLocation = reported.location
        authorities.reportedTrashDisplayURL = reported.displayURL
    }

    // swiftlint:disable:next function_parameter_count
    private func restoreParentLocator(
        bookmark: inout Data?, displayURL: inout URL?, leafName: String?,
        expectation: WorkspaceMutationOperationRecoveryRecord.Expectation,
        authorityExpectation: inout WorkspaceMutationOperationRecoveryRecord.Expectation?,
        didUpdate: inout Bool
    ) -> WorkspaceFileSystemLocation? {
        let parent = restoredWorkspaceMutationParentEntryAuthority(
            bookmarkData: bookmark, recordedDisplayURL: displayURL,
            leafName: leafName, expectingParent: expectation.runtimeValue
        )
        if leafName != nil, let refreshed = parent.refreshedBookmarkData, let url = parent.displayURL {
            bookmark = refreshed
            displayURL = url
            authorityExpectation = expectation
            didUpdate = true
        }
        return parent.location
    }

    private func restoreItemLocator(
        bookmark: inout Data?, displayURL: inout URL?,
        expectation: WorkspaceItemMutationExpectation, didUpdate: inout Bool
    ) -> RestoredMutationBookmarkAuthority {
        let item = restoredWorkspaceMutationBookmarkAuthority(
            bookmarkData: bookmark, recordedDisplayURL: displayURL, expecting: expectation
        )
        if let refreshed = item.refreshedBookmarkData, let url = item.displayURL {
            bookmark = refreshed
            displayURL = url
            didUpdate = true
        }
        return item
    }

    func standaloneWorkspaceMutationLocation(
        at fileURL: URL, expecting expectation: WorkspaceItemMutationExpectation
    ) -> WorkspaceFileSystemLocation? {
        try? SecurityScopedAccess.withAccess(to: fileURL) {
            let location = try WorkspaceFileSystemLocation(fileURL: fileURL)
            guard workspaceMutationExactExpectationState(
                at: location, expecting: expectation, parentExpectation: nil
            ) == .expected else { throw WorkspaceMutationOperationRecoveryError.invalidRecord(fileURL) }
            return location
        }
    }

    func standaloneWorkspaceMutationChildLocation(
        parentURL: URL, leafName: String, expectingParent parentExpectation: WorkspaceItemMutationExpectation
    ) -> WorkspaceFileSystemLocation? {
        guard !leafName.isEmpty, leafName != ".", leafName != "..",
              !leafName.contains("/"), !leafName.utf8.contains(0)
        else { return nil }
        return try? SecurityScopedAccess.withAccess(to: parentURL) {
            let parentAuthority = try WorkspaceFileSystemRootAuthority(rootURL: parentURL, securityScopedURL: parentURL)
            guard parentAuthority.directoryMutationExpectation == parentExpectation else {
                throw WorkspaceMutationOperationRecoveryError.invalidRecord(parentURL)
            }
            return try parentAuthority.location(relativePath: leafName)
        }
    }

    private func captureBookmark(
        at url: URL, validating location: (URL) -> WorkspaceFileSystemLocation?
    ) throws -> WorkspaceMutationBookmarkAuthority {
        let data = try workspaceMutationBookmarkAccess.makeBookmark(for: url)
        guard let resolved = try resolveBookmark(data, validating: location) else {
            throw WorkspaceMutationOperationRecoveryError.invalidRecord(url)
        }
        return resolved.authority
    }

    private func restoreBookmark(
        _ bookmarkData: Data?, recordedDisplayURL: URL?, validating location: (URL) -> WorkspaceFileSystemLocation?
    ) -> RestoredMutationBookmarkAuthority {
        guard let bookmarkData, let resolved = try? resolveBookmark(bookmarkData, validating: location) else {
            return .unavailable
        }
        let authority = resolved.authority
        let needsWriteback = resolved.didRefresh || recordedDisplayURL != authority.displayURL
        return RestoredMutationBookmarkAuthority(
            location: authority.location, refreshedBookmarkData: needsWriteback ? authority.bookmarkData : nil,
            displayURL: authority.displayURL
        )
    }

    /// Validate the original resolution before refreshing, then validate the new resolution
    /// independently. A refresh can return the same bytes and still require journal writeback.
    private func resolveBookmark(
        _ bookmarkData: Data, validating locationForURL: (URL) -> WorkspaceFileSystemLocation?
    ) throws -> (authority: WorkspaceMutationBookmarkAuthority, didRefresh: Bool)? {
        var data = bookmarkData
        var resolution = try workspaceMutationBookmarkAccess.resolveBookmark(data)
        guard var location = locationForURL(resolution.fileURL) else { return nil }
        let didRefresh = resolution.isStale
        if didRefresh {
            data = try workspaceMutationBookmarkAccess.makeBookmark(for: resolution.fileURL)
            resolution = try workspaceMutationBookmarkAccess.resolveBookmark(data)
            guard !resolution.isStale, let refreshedLocation = locationForURL(resolution.fileURL) else { return nil }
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
        at location: WorkspaceFileSystemLocation, expecting expectation: WorkspaceItemMutationExpectation,
        parentExpectation: WorkspaceItemMutationExpectation?
    ) -> WorkspaceMutationExactExpectationState {
        if let parentExpectation,
           (try? WorkspaceNoFollowItemInspector.inspectParent(of: location)) != parentExpectation
        {
            return .indeterminate
        }
        do {
            return try WorkspaceNoFollowItemInspector
                .inspectExact(at: location) == expectation ? .expected : .different
        } catch WorkspaceAnchoredFileSystemError.missing { return .missing } catch { return .indeterminate }
    }

    func workspaceMutationExactEntryAddressMatches(
        _ lhs: WorkspaceFileSystemLocation, _ rhs: WorkspaceFileSystemLocation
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
