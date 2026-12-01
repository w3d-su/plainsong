import Foundation
import WorkspaceKit

extension WorkspaceMutationOperationRecoveryRecord {
    enum CreationKind: String, Codable {
        case file
        case folder
    }

    enum CreationRecoveryState: Codable, Equatable {
        case none
        case removalIndeterminate(relativePath: String)
        case retained(relativePath: String)
        case unknown
    }

    enum CreationPublicationPhase: String, Codable, Equatable {
        case planned
        case prepared
        case committedCleanup
    }

    struct Creation: Codable, Equatable {
        let destinationRelativePath: String
        let kind: CreationKind
        let parentExpectation: Expectation?
        /// Exact publication slot authority. The bookmark names the original destination
        /// parent and the leaf preserves the literal spelling selected by the user.
        private(set) var destinationParentBookmarkData: Data?
        private(set) var destinationParentDisplayURL: URL?
        private(set) var destinationLeafName: String?
        private(set) var destinationParentAuthorityExpectation: Expectation?
        /// Optional for backward-compatible decoding. Absence is an unknown publication phase
        /// and must never be inferred from `isPlanned` or filesystem observation.
        let publicationPhase: CreationPublicationPhase?
        let isPlanned: Bool?
        let expectedCreatedItem: Expectation?
        /// Restart-durable authority for the prepared artifact. This bookmark is captured and
        /// resolved before WorkspaceKit is allowed to publish the staging entry.
        private(set) var createdItemBookmarkData: Data?
        private(set) var createdItemDisplayURL: URL?
        let reason: WorkspaceItemMutationFailure
        let recoveryState: CreationRecoveryState
        let recoveryExpectation: Expectation?
        let publicationSourceRelativePath: String?
        let actualPublishedExpectation: Expectation?

        init(
            destinationRelativePath: String,
            kind: CreationKind,
            parentExpectation: Expectation? = nil,
            destinationParentBookmarkData: Data? = nil,
            destinationParentDisplayURL: URL? = nil,
            destinationLeafName: String? = nil,
            destinationParentAuthorityExpectation: Expectation? = nil,
            publicationPhase: CreationPublicationPhase? = nil,
            isPlanned: Bool? = nil,
            expectedCreatedItem: Expectation?,
            createdItemBookmarkData: Data? = nil,
            createdItemDisplayURL: URL? = nil,
            reason: WorkspaceItemMutationFailure,
            recoveryState: CreationRecoveryState,
            recoveryExpectation: Expectation?,
            publicationSourceRelativePath: String?,
            actualPublishedExpectation: Expectation?
        ) {
            self.destinationRelativePath = destinationRelativePath
            self.kind = kind
            self.parentExpectation = parentExpectation
            self.destinationParentBookmarkData = destinationParentBookmarkData
            self.destinationParentDisplayURL = destinationParentDisplayURL
            self.destinationLeafName = destinationLeafName
            self.destinationParentAuthorityExpectation =
                destinationParentAuthorityExpectation
            self.publicationPhase = publicationPhase
            self.isPlanned = isPlanned
            self.expectedCreatedItem = expectedCreatedItem
            self.createdItemBookmarkData = createdItemBookmarkData
            self.createdItemDisplayURL = createdItemDisplayURL
            self.reason = reason
            self.recoveryState = recoveryState
            self.recoveryExpectation = recoveryExpectation
            self.publicationSourceRelativePath = publicationSourceRelativePath
            self.actualPublishedExpectation = actualPublishedExpectation
        }

        var destinationLocatorParentExpectation: Expectation? {
            destinationParentAuthorityExpectation ?? parentExpectation
        }

        func replacingDestinationParentLocator(
            bookmarkData: Data,
            displayURL: URL,
            leafName: String,
            parentExpectation: Expectation
        ) -> Creation {
            var copy = self
            copy.destinationParentBookmarkData = bookmarkData
            copy.destinationParentDisplayURL = displayURL
            copy.destinationLeafName = leafName
            copy.destinationParentAuthorityExpectation = parentExpectation
            return copy
        }

        func replacingCreatedItemAuthority(
            bookmarkData: Data,
            displayURL: URL
        ) -> Creation {
            var copy = self
            copy.createdItemBookmarkData = bookmarkData
            copy.createdItemDisplayURL = displayURL
            return copy
        }
    }
}
