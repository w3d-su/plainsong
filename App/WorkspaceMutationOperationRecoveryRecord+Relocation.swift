import Foundation
import WorkspaceKit

extension WorkspaceMutationOperationRecoveryRecord {
    enum RelocationSessionCommitPhase: String, Codable, Equatable {
        case pendingSessionCommit
        case committedCleanup
    }

    struct Relocation: Codable, Equatable {
        let sourceRelativePath: String
        let destinationRelativePath: String
        let expectation: Expectation
        let sourceParentExpectation: Expectation
        let destinationParentExpectation: Expectation
        /// Exact source slot authority: a parent bookmark plus literal leaf name. The display
        /// URL is diagnostics only. The optional expectation can diverge from the operation's
        /// original source parent as recovery alternates which retained slot owns the item.
        private(set) var sourceParentBookmarkData: Data?
        private(set) var sourceParentDisplayURL: URL?
        private(set) var sourceLeafName: String?
        private(set) var sourceParentAuthorityExpectation: Expectation?
        /// Restart-durable authority for the exact destination parent captured before
        /// publication. The display URL is diagnostics/UI only and must never be used to
        /// reconstruct filesystem authority when the bookmark is unavailable.
        private(set) var destinationParentBookmarkData: Data?
        private(set) var destinationParentDisplayURL: URL?
        /// Literal final component paired with `destinationParentBookmarkData`. Keeping the
        /// leaf separate avoids re-parsing a stale root-relative display path after the parent
        /// moves outside the workspace.
        private(set) var destinationLeafName: String?
        private(set) var destinationParentAuthorityExpectation: Expectation?
        /// Supplementary relocated-item identity. Hard links mean this cannot be the sole
        /// mutation authority; recovery must use a validated parent bookmark plus literal leaf.
        private(set) var relocatedItemBookmarkData: Data?
        private(set) var relocatedItemDisplayURL: URL?
        /// Optional only for backward-compatible decoding. Absence is an unknown commit phase,
        /// never evidence that the session commit is still pending.
        let sessionCommitPhase: RelocationSessionCommitPhase?
        let reason: WorkspaceItemMutationFailure
        let actualMovedExpectation: Expectation?

        init(
            sourceRelativePath: String,
            destinationRelativePath: String,
            expectation: Expectation,
            sourceParentExpectation: Expectation,
            destinationParentExpectation: Expectation,
            sourceParentBookmarkData: Data? = nil,
            sourceParentDisplayURL: URL? = nil,
            sourceLeafName: String? = nil,
            sourceParentAuthorityExpectation: Expectation? = nil,
            destinationParentBookmarkData: Data? = nil,
            destinationParentDisplayURL: URL? = nil,
            destinationLeafName: String? = nil,
            destinationParentAuthorityExpectation: Expectation? = nil,
            relocatedItemBookmarkData: Data? = nil,
            relocatedItemDisplayURL: URL? = nil,
            sessionCommitPhase: RelocationSessionCommitPhase? = nil,
            reason: WorkspaceItemMutationFailure,
            actualMovedExpectation: Expectation?
        ) {
            self.sourceRelativePath = sourceRelativePath
            self.destinationRelativePath = destinationRelativePath
            self.expectation = expectation
            self.sourceParentExpectation = sourceParentExpectation
            self.destinationParentExpectation = destinationParentExpectation
            self.sourceParentBookmarkData = sourceParentBookmarkData
            self.sourceParentDisplayURL = sourceParentDisplayURL
            self.sourceLeafName = sourceLeafName
            self.sourceParentAuthorityExpectation = sourceParentAuthorityExpectation
            self.destinationParentBookmarkData = destinationParentBookmarkData
            self.destinationParentDisplayURL = destinationParentDisplayURL
            self.destinationLeafName = destinationLeafName
            self.destinationParentAuthorityExpectation =
                destinationParentAuthorityExpectation
            self.relocatedItemBookmarkData = relocatedItemBookmarkData
            self.relocatedItemDisplayURL = relocatedItemDisplayURL
            self.sessionCommitPhase = sessionCommitPhase
            self.reason = reason
            self.actualMovedExpectation = actualMovedExpectation
        }

        var sourceLocatorParentExpectation: Expectation {
            sourceParentAuthorityExpectation ?? sourceParentExpectation
        }

        var destinationLocatorParentExpectation: Expectation {
            destinationParentAuthorityExpectation ?? destinationParentExpectation
        }
    }
}

extension WorkspaceMutationOperationRecoveryRecord.Relocation {
    func replacingSourceParentLocator(
        bookmarkData: Data,
        displayURL: URL,
        leafName: String,
        parentExpectation: WorkspaceMutationOperationRecoveryRecord.Expectation
    ) -> Self {
        var copy = self
        copy.sourceParentBookmarkData = bookmarkData
        copy.sourceParentDisplayURL = displayURL
        copy.sourceLeafName = leafName
        copy.sourceParentAuthorityExpectation = parentExpectation
        return copy
    }

    func replacingDestinationParentLocator(
        bookmarkData: Data,
        displayURL: URL,
        leafName: String,
        parentExpectation: WorkspaceMutationOperationRecoveryRecord.Expectation
    ) -> Self {
        var copy = self
        copy.destinationParentBookmarkData = bookmarkData
        copy.destinationParentDisplayURL = displayURL
        copy.destinationLeafName = leafName
        copy.destinationParentAuthorityExpectation = parentExpectation
        return copy
    }

    func replacingRelocatedItemAuthority(
        bookmarkData: Data,
        displayURL: URL
    ) -> Self {
        var copy = self
        copy.relocatedItemBookmarkData = bookmarkData
        copy.relocatedItemDisplayURL = displayURL
        return copy
    }
}
