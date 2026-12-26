import Foundation
import WorkspaceKit

enum WorkspaceMutationExactExpectationState: Equatable { case expected, missing, different, indeterminate }
struct WorkspaceMutationBookmarkResolution { let fileURL: URL, isStale: Bool }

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
        let url = try URL(
            resolvingBookmarkData: bookmarkData, options: [.withSecurityScope],
            relativeTo: nil, bookmarkDataIsStale: &isStale
        )
        return .init(fileURL: url, isStale: isStale)
    }
}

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

    struct WorkspaceMutationBookmarkAuthority { let location: FSLocation, bookmarkData: Data, displayURL: URL }
    struct RestoredMutationBookmarkAuthority {
        static let unavailable = Self(location: nil, refreshedBookmarkData: nil, displayURL: nil)
        let location: FSLocation?, refreshedBookmarkData: Data?, displayURL: URL?
    }

    enum RecoveryLocatorSlot: Hashable {
        case creationDestParent, creationItem, relocSrcParent, relocDstParent, relocItem
        case trashSrcParent, trashItem, reportedTrash
    }

    struct RestoredRecoveryAuthorities {
        var locations: [RecoveryLocatorSlot: FSLocation] = [:], reportedTrashDisplayURL: URL?
        subscript(_ slot: RecoveryLocatorSlot) -> FSLocation? {
            get { locations[slot] }
            set { locations[slot] = newValue }
        }
    }

    struct RestoredRecordBookmarkLocators {
        let record: OpRecord, authorities: RestoredRecoveryAuthorities, didUpdate: Bool
    }

    func captureWorkspaceMutationParentAuthority(
        for location: FSLocation, expecting parentExp: ItemExp
    ) throws -> WorkspaceMutationBookmarkAuthority {
        try SecurityScopedAccess.withAccess(to: location.securityScopedURL) {
            let standalone = try FSLocation(fileURL: location.fileURL)
            return try captureWorkspaceMutationBookmarkAuthority(
                at: standalone.rootAuthority.canonicalRootURL,
                destinationLeafName: standalone.relativePath, expectingParent: parentExp
            )
        }
    }

    func captureWorkspaceMutationBookmarkAuthority(
        at destinationParentURL: URL, destinationLeafName: String, expectingParent parentExp: ItemExp
    ) throws -> WorkspaceMutationBookmarkAuthority {
        try captureBookmark(at: destinationParentURL) {
            standaloneChildLocation(parentURL: $0, leafName: destinationLeafName, expectingParent: parentExp)
        }
    }

    func captureWorkspaceMutationItemBookmarkAuthority(
        at itemURL: URL, expecting exp: ItemExp
    ) throws -> WorkspaceMutationBookmarkAuthority {
        try captureBookmark(at: itemURL) { standaloneItemLocation(at: $0, expecting: exp) }
    }

    func restoredWorkspaceMutationParentEntryAuthority(
        bookmarkData: Data?, recordedDisplayURL: URL?, leafName: String?, expectingParent parentExp: ItemExp
    ) -> RestoredMutationBookmarkAuthority {
        guard let leafName else { return .unavailable }
        return restoreBookmark(bookmarkData, recordedDisplayURL: recordedDisplayURL) {
            standaloneChildLocation(parentURL: $0, leafName: leafName, expectingParent: parentExp)
        }
    }

    func restoredWorkspaceMutationBookmarkAuthority(
        bookmarkData: Data?, recordedDisplayURL: URL?, expecting exp: ItemExp
    ) -> RestoredMutationBookmarkAuthority {
        restoreBookmark(bookmarkData, recordedDisplayURL: recordedDisplayURL) {
            standaloneItemLocation(at: $0, expecting: exp)
        }
    }

    func restorePersistedOperationRecord(
        id: UUID, persistIfUpdated: Bool = true
    ) throws -> RestoredRecordBookmarkLocators? {
        guard let record = registry.opRecoveryRecords[id] else { return nil }
        let restored = restoreRecordBookmarkLocators(record)
        if persistIfUpdated, restored.didUpdate {
            try registry.opRecoveryStore.upsert(restored.record)
            registry.opRecoveryRecords[restored.record.id] = restored.record
        }
        return restored
    }

    func restoreRecordBookmarkLocators(_ record: OpRecord) -> RestoredRecordBookmarkLocators {
        var auth = RestoredRecoveryAuthorities(); var didUpdate = false; var payload = record.payload
        switch payload {
        case var .creation(ctx):
            if let exp = ctx.destinationLocatorParentExpectation {
                auth[.creationDestParent] = restoreParentLocator(
                    &ctx.destinationParentBookmarkData, &ctx.destinationParentDisplayURL,
                    &ctx.destinationParentAuthorityExpectation, spec: (ctx.destinationLeafName, exp),
                    didUpdate: &didUpdate
                )
            }
            if let exp = ctx.expectedCreatedItem ?? ctx.recoveryExpectation {
                auth[.creationItem] = restoreItemLocator(
                    &ctx.createdItemBookmarkData, &ctx.createdItemDisplayURL, exp: exp.runtimeValue,
                    didUpdate: &didUpdate
                ).location
            }
            payload = .creation(ctx)
        case var .relocation(ctx):
            auth[.relocSrcParent] = restoreParentLocator(
                &ctx.sourceParentBookmarkData, &ctx.sourceParentDisplayURL, &ctx.sourceParentAuthorityExpectation,
                spec: (ctx.sourceLeafName, ctx.sourceLocatorParentExpectation), didUpdate: &didUpdate
            )
            auth[.relocDstParent] = restoreParentLocator(
                &ctx.destinationParentBookmarkData, &ctx.destinationParentDisplayURL,
                &ctx.destinationParentAuthorityExpectation,
                spec: (ctx.destinationLeafName, ctx.destinationLocatorParentExpectation), didUpdate: &didUpdate
            )
            auth[.relocItem] = restoreItemLocator(
                &ctx.relocatedItemBookmarkData, &ctx.relocatedItemDisplayURL,
                exp: ctx.expectation.runtimeValue, didUpdate: &didUpdate
            ).location
            payload = .relocation(ctx)
        case var .trash(ctx):
            restoreTrashBookmarkLocators(&ctx, auth: &auth, didUpdate: &didUpdate)
            payload = .trash(ctx)
        }
        let updated = didUpdate ? record
            .replacingPayload(payload, textRecoveryRecords: record.textRecoveryRecords) : record
        return .init(record: updated, authorities: auth, didUpdate: didUpdate)
    }

    private func restoreTrashBookmarkLocators(
        _ ctx: inout OpRecord.Trash, auth: inout RestoredRecoveryAuthorities, didUpdate: inout Bool
    ) {
        auth[.trashSrcParent] = restoreParentLocator(
            &ctx.sourceParentBookmarkData, &ctx.sourceParentDisplayURL, &ctx.sourceParentAuthorityExpectation,
            spec: (ctx.sourceLeafName, ctx.sourceLocatorParentExpectation), didUpdate: &didUpdate
        )
        auth[.trashItem] = restoreItemLocator(
            &ctx.expectedItemBookmarkData, &ctx.expectedItemDisplayURL,
            exp: ctx.expectation.runtimeValue, didUpdate: &didUpdate
        ).location
        let rep = restoreItemLocator(
            &ctx.reportedTrashBookmarkData, &ctx.reportedTrashURL,
            exp: ctx.expectation.runtimeValue, didUpdate: &didUpdate
        )
        auth[.reportedTrash] = rep.location; auth.reportedTrashDisplayURL = rep.displayURL
    }

    private func restoreParentLocator(
        _ bookmark: inout Data?, _ url: inout URL?, _ authExp: inout RecExp?,
        spec: (leaf: String?, exp: RecExp), didUpdate: inout Bool
    ) -> FSLocation? {
        let res = restoredWorkspaceMutationParentEntryAuthority(
            bookmarkData: bookmark, recordedDisplayURL: url, leafName: spec.leaf, expectingParent: spec.exp.runtimeValue
        )
        if spec.leaf != nil, let refreshed = res.refreshedBookmarkData, let newURL = res.displayURL {
            bookmark = refreshed; url = newURL; authExp = spec.exp; didUpdate = true
        }
        return res.location
    }

    private func restoreItemLocator(
        _ bookmark: inout Data?, _ url: inout URL?, exp: ItemExp, didUpdate: inout Bool
    ) -> RestoredMutationBookmarkAuthority {
        let res = restoredWorkspaceMutationBookmarkAuthority(
            bookmarkData: bookmark,
            recordedDisplayURL: url,
            expecting: exp
        )
        if let refreshed = res.refreshedBookmarkData, let newURL = res.displayURL {
            bookmark = refreshed; url = newURL; didUpdate = true
        }
        return res
    }

    private func standaloneItemLocation(at fileURL: URL, expecting exp: ItemExp) -> FSLocation? {
        try? SecurityScopedAccess.withAccess(to: fileURL) {
            let loc = try FSLocation(fileURL: fileURL)
            guard mutationExpectationState(at: loc, expecting: exp) == .expected else {
                throw WorkspaceMutationOperationRecoveryError.invalidRecord(fileURL)
            }
            return loc
        }
    }

    private func standaloneChildLocation(parentURL: URL, leafName: String,
                                         expectingParent parentExp: ItemExp) -> FSLocation?
    {
        guard !leafName.isEmpty, leafName != ".", leafName != "..", !leafName.contains("/"), !leafName.utf8.contains(0)
        else { return nil }
        return try? SecurityScopedAccess.withAccess(to: parentURL) {
            let auth = try FSRootAuthority(rootURL: parentURL, securityScopedURL: parentURL)
            guard auth.directoryMutationExpectation == parentExp else {
                throw WorkspaceMutationOperationRecoveryError.invalidRecord(parentURL)
            }
            return try auth.location(relativePath: leafName)
        }
    }

    private func captureBookmark(at url: URL,
                                 validating loc: (URL) -> FSLocation?) throws -> WorkspaceMutationBookmarkAuthority
    {
        let data = try workspaceMutationBookmarkAccess.makeBookmark(for: url)
        guard let resolved = try resolveBookmark(data, validating: loc) else {
            throw WorkspaceMutationOperationRecoveryError.invalidRecord(url)
        }
        return resolved.authority
    }

    private func restoreBookmark(
        _ data: Data?, recordedDisplayURL: URL?, validating loc: (URL) -> FSLocation?
    ) -> RestoredMutationBookmarkAuthority {
        guard let data, let resolved = try? resolveBookmark(data, validating: loc) else { return .unavailable }
        let auth = resolved.authority
        let needsWrite = resolved.didRefresh || recordedDisplayURL != auth.displayURL
        return .init(
            location: auth.location,
            refreshedBookmarkData: needsWrite ? auth.bookmarkData : nil,
            displayURL: auth.displayURL
        )
    }

    private func resolveBookmark(
        _ data: Data, validating locForURL: (URL) -> FSLocation?
    ) throws -> (authority: WorkspaceMutationBookmarkAuthority, didRefresh: Bool)? {
        var bookmark = data; var res = try workspaceMutationBookmarkAccess.resolveBookmark(bookmark)
        guard var location = locForURL(res.fileURL) else { return nil }
        let refreshed = res.isStale
        if refreshed {
            bookmark = try workspaceMutationBookmarkAccess.makeBookmark(for: res.fileURL)
            res = try workspaceMutationBookmarkAccess.resolveBookmark(bookmark)
            guard !res.isStale, let nextLoc = locForURL(res.fileURL) else { return nil }
            location = nextLoc
        }
        return (.init(location: location, bookmarkData: bookmark, displayURL: res.fileURL), refreshed)
    }

    func mutationProvenTwice(_ check: () -> Bool) -> Bool {
        check() && check()
    }

    func mutationLocationClear(_ state: WorkspaceMutationExactExpectationState) -> Bool {
        state == .missing || state == .different
    }

    func mutationExpectationState(
        at location: FSLocation, expecting exp: ItemExp, parent parentExp: ItemExp? = nil
    ) -> WorkspaceMutationExactExpectationState {
        if let parentExp, (try? WorkspaceNoFollowItemInspector.inspectParent(of: location)) != parentExp {
            return .indeterminate
        }
        do {
            return try WorkspaceNoFollowItemInspector.inspectExact(at: location) == exp ? .expected : .different
        } catch WorkspaceAnchoredFileSystemError.missing { return .missing } catch { return .indeterminate }
    }

    func mutationEntryAddressMatches(_ lhs: FSLocation, _ rhs: FSLocation) -> Bool {
        guard let lhsLeaf = exactRelativePathComponents(lhs.relativePath).last,
              let rhsLeaf = exactRelativePathComponents(rhs.relativePath).last,
              lhsLeaf.utf8.elementsEqual(rhsLeaf.utf8),
              let lhsParent = try? WorkspaceNoFollowItemInspector.inspectParent(of: lhs),
              let rhsParent = try? WorkspaceNoFollowItemInspector.inspectParent(of: rhs)
        else { return false }
        return lhsParent == rhsParent
    }
}
