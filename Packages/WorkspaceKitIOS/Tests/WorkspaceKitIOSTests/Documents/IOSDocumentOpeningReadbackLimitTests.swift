import MarkdownCore
@testable import WorkspaceKitIOS
import XCTest

/// An open that reaches `maximumOpeningReadbacks` publishes its last bytes and verifies the
/// unread notice with an ordinary observation. These cover how that observation ends.
@MainActor
final class IOSDocumentOpeningReadbackLimitTests: XCTestCase {
    func testFailedFollowUpReadRecoversOnAMatchingRead() async throws {
        let harness = DocumentIOHarness()
        let (handle, port) = try await openPastReadbackLimit(harness)
        await harness.coordinator.setReadFailure(.offline)
        await harness.coordinator.unblockReads()
        await waitUntil {
            if case .unavailable = harness.store.state(for: handle.identity) { return true }
            return false
        }
        XCTAssertEqual(harness.store.byIdentity[handle.identity]?.isUntouchedOpeningSnapshot, true)

        // The provider is back and reports a change whose bytes match the published snapshot.
        await harness.coordinator.setReadFailure(nil)
        await harness.coordinator.setBlockReads(false)
        port.emit(.externalChange)
        await waitUntil { harness.store.state(for: handle.identity)?.canWrite == true }
        XCTAssertEqual(handle.session.text, "newest")
        XCTAssertFalse(handle.session.isDirty)
        XCTAssertTrue(port.written.isEmpty)
    }

    func testChangedFollowUpReadProposesReload() async throws {
        let harness = DocumentIOHarness()
        let (handle, port) = try await openPastReadbackLimit(harness)
        await harness.coordinator.setBytes(Data("written meanwhile".utf8))
        await harness.coordinator.setBlockReads(false)
        await harness.coordinator.unblockReads()
        await waitUntil { harness.store.byIdentity[handle.identity]?.pendingProposal != nil }

        let proposal = try XCTUnwrap(harness.store.byIdentity[handle.identity]?.pendingProposal)
        XCTAssertEqual(proposal.text, "written meanwhile")
        XCTAssertEqual(proposal.capturedRevision.version, 0)
        XCTAssertTrue(harness.events.contains { event in
            if case let .externalReloadRequested(requested) = event {
                return requested.operationID == proposal.operationID
            }
            return false
        })
        XCTAssertEqual(handle.session.text, "newest", "the editor installs the proposal, not the store")
        XCTAssertFalse(handle.session.isDirty)
        XCTAssertEqual(harness.store.state(for: handle.identity)?.canWrite, false)
        XCTAssertTrue(port.written.isEmpty)
    }

    /// A deletion fences the session before its follow-up read fails. The deletion wins: the
    /// snapshot is not untouched, so close keeps it as the only copy.
    func testDeletionBeforeAFailedFollowUpReadKeepsTheDraft() async throws {
        let harness = DocumentIOHarness()
        let (handle, port) = try await openPastReadbackLimit(harness)
        port.emit(.deleted)
        await harness.coordinator.setReadFailure(.offline)
        await harness.coordinator.unblockReads()
        await waitUntil { harness.store.byIdentity[handle.identity]?.externalToken == nil }
        XCTAssertEqual(harness.store.byIdentity[handle.identity]?.isUntouchedOpeningSnapshot, false)
        try await assertCloseRetainsDraft(harness, handle, source: "newest", port: port)
    }

    /// The follow-up read can find the file gone before the presenter reports the deletion.
    func testMissingFileOnTheFollowUpReadKeepsTheDraft() async throws {
        let harness = DocumentIOHarness()
        let (handle, port) = try await openPastReadbackLimit(harness)
        await harness.coordinator.setReadFailure(.notFound)
        await harness.coordinator.unblockReads()
        await waitUntil { harness.store.byIdentity[handle.identity]?.externalToken == nil }
        XCTAssertEqual(harness.store.byIdentity[handle.identity]?.isUntouchedOpeningSnapshot, false)
        try await assertCloseRetainsDraft(harness, handle, source: "newest", port: port)
    }

    /// Reports a change during every opening readback, so the open publishes at the limit and
    /// its follow-up observation read is left blocked.
    private func openPastReadbackLimit(
        _ harness: DocumentIOHarness
    ) async throws -> (IOSDocumentHandle, ScriptedFilePort) {
        harness.ports.blockOpen = true
        await harness.coordinator.setBlockReads(true)
        await harness.coordinator.setBytes(Data("newest".utf8))
        let published = expectation(description: "open published at the readback limit")
        let opening = Task {
            defer { published.fulfill() }
            return try await harness.openNote(text: "old")
        }
        await waitUntil { harness.ports.created.first?.parked == 1 }
        let port = try XCTUnwrap(harness.ports.created.first)
        port.emit(.externalChange)
        port.releaseOne()
        let limit = IOSUIDocumentStore.maximumOpeningReadbacks
        for read in 1 ... limit {
            await waitUntil { await harness.coordinator.blockedReads() == read }
            port.emit(.externalChange)
            await harness.coordinator.unblockReads()
        }
        // An open that waited for its follow-up read would hold this test forever: release
        // the read so it fails instead.
        if await XCTWaiter.fulfillment(of: [published], timeout: 2) != .completed {
            await harness.coordinator.setBlockReads(false)
            await harness.coordinator.unblockReads()
            _ = try? await opening.value
            throw ReadbackLimitTestFailure.openWaitedForFollowUpRead
        }
        let handle = try await opening.value
        await waitUntil { await harness.coordinator.blockedReads() == limit + 1 }
        XCTAssertEqual(handle.session.text, "newest")
        XCTAssertEqual(harness.store.state(for: handle.identity)?.canWrite, false)
        return (handle, port)
    }
}

private enum ReadbackLimitTestFailure: Error {
    case openWaitedForFollowUpRead
}
