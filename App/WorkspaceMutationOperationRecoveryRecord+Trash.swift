import Foundation
import WorkspaceKit

extension WorkspaceMutationOperationRecoveryRecord {
    enum TrashCleanupState: Codable, Equatable {
        case notCreated
        case removalIndeterminate(relativePath: String)
        case removed
    }

    enum TrashSessionCommitPhase: String, Codable, Equatable {
        case pendingSessionCommit
        case committedCleanup
    }

    struct Trash: Codable, Equatable {
        let sourceRelativePath: String
        let expectation: Expectation
        let sourceParentExpectation: Expectation
        /// Exact original source slot authority. Recovery may inspect an item bookmark as
        /// supplementary identity evidence, but mutation requires this parent bookmark plus the
        /// literal leaf spelling so a hard-link alias cannot redirect the operation.
        private(set) var sourceParentBookmarkData: Data?
        private(set) var sourceParentDisplayURL: URL?
        private(set) var sourceLeafName: String?
        private(set) var sourceParentAuthorityExpectation: Expectation?
        /// Restart-durable authority for the expected item while an automatic recovery rename
        /// is in flight. The URL is diagnostics only; bookmark resolution and exact identity
        /// validation are required before this locator can authorize reconciliation.
        private(set) var expectedItemBookmarkData: Data?
        private(set) var expectedItemDisplayURL: URL?
        /// Optional for backward-compatible decoding. Absence is an unknown commit phase and
        /// must never be inferred to mean that the App session commit is still pending.
        let sessionCommitPhase: TrashSessionCommitPhase?
        let reason: WorkspaceItemMutationFailure
        let recoveryRelativePath: String?
        private(set) var reportedTrashURL: URL?
        private(set) var reportedTrashBookmarkData: Data?
        let cleanupState: TrashCleanupState
        let actualStagedExpectation: Expectation?
        let actualStagedEntryRecoveryRelativePath: String?

        init(
            sourceRelativePath: String,
            expectation: Expectation,
            sourceParentExpectation: Expectation,
            sourceParentBookmarkData: Data? = nil,
            sourceParentDisplayURL: URL? = nil,
            sourceLeafName: String? = nil,
            sourceParentAuthorityExpectation: Expectation? = nil,
            expectedItemBookmarkData: Data? = nil,
            expectedItemDisplayURL: URL? = nil,
            sessionCommitPhase: TrashSessionCommitPhase? = nil,
            reason: WorkspaceItemMutationFailure,
            recoveryRelativePath: String?,
            reportedTrashURL: URL?,
            reportedTrashBookmarkData: Data?,
            cleanupState: TrashCleanupState,
            actualStagedExpectation: Expectation?,
            actualStagedEntryRecoveryRelativePath: String?
        ) {
            self.sourceRelativePath = sourceRelativePath
            self.expectation = expectation
            self.sourceParentExpectation = sourceParentExpectation
            self.sourceParentBookmarkData = sourceParentBookmarkData
            self.sourceParentDisplayURL = sourceParentDisplayURL
            self.sourceLeafName = sourceLeafName
            self.sourceParentAuthorityExpectation = sourceParentAuthorityExpectation
            self.expectedItemBookmarkData = expectedItemBookmarkData
            self.expectedItemDisplayURL = expectedItemDisplayURL
            self.sessionCommitPhase = sessionCommitPhase
            self.reason = reason
            self.recoveryRelativePath = recoveryRelativePath
            self.reportedTrashURL = reportedTrashURL
            self.reportedTrashBookmarkData = reportedTrashBookmarkData
            self.cleanupState = cleanupState
            self.actualStagedExpectation = actualStagedExpectation
            self.actualStagedEntryRecoveryRelativePath =
                actualStagedEntryRecoveryRelativePath
        }

        func replacingReportedTrashAuthority(
            bookmarkData: Data,
            displayURL: URL
        ) -> Trash {
            var copy = self
            copy.reportedTrashURL = displayURL
            copy.reportedTrashBookmarkData = bookmarkData
            return copy
        }

        var sourceLocatorParentExpectation: Expectation {
            sourceParentAuthorityExpectation ?? sourceParentExpectation
        }

        func replacingSourceParentLocator(
            bookmarkData: Data,
            displayURL: URL,
            leafName: String,
            parentExpectation: Expectation
        ) -> Trash {
            var copy = self
            copy.sourceParentBookmarkData = bookmarkData
            copy.sourceParentDisplayURL = displayURL
            copy.sourceLeafName = leafName
            copy.sourceParentAuthorityExpectation = parentExpectation
            return copy
        }

        func replacingExpectedItemAuthority(
            bookmarkData: Data,
            displayURL: URL
        ) -> Trash {
            var copy = self
            copy.expectedItemBookmarkData = bookmarkData
            copy.expectedItemDisplayURL = displayURL
            return copy
        }
    }
}
