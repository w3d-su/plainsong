@testable import WorkspaceKitIOS
import XCTest

/// A read that finds no file is a deletion even before the file presenter reports one, so
/// the snapshot it leaves can be the only copy.
@MainActor
final class IOSDocumentOpeningMissingFileTests: XCTestCase {
    /// The coordinated read can find the file gone before the presenter's deletion notice
    /// reaches the store. The snapshot can then be the only copy.
    func testMissingFileDuringOpenReadbackKeepsTheDraft() async throws {
        let harness = DocumentIOHarness()
        harness.ports.blockOpen = true
        await harness.coordinator.setReadFailure(.notFound)
        let opening = Task { try await harness.openNote(text: "cached") }
        await waitUntil { harness.ports.created.first?.parked == 1 }
        let port = try XCTUnwrap(harness.ports.created.first)
        port.emit(.externalChange)
        port.releaseOne()
        let handle = try await opening.value
        XCTAssertEqual(harness.store.byIdentity[handle.identity]?.isUntouchedOpeningSnapshot, false)
        try await assertCloseRetainsDraft(harness, handle, source: "cached", port: port)
    }

    /// A transient failure leaves an untouched snapshot; a later read that finds no file
    /// turns it back into a missing file's snapshot.
    func testMissingFileAfterAFailedOpenReadbackKeepsTheDraft() async throws {
        let harness = DocumentIOHarness()
        harness.ports.blockOpen = true
        await harness.coordinator.setReadFailure(.offline)
        let opening = Task { try await harness.openNote(text: "cached") }
        await waitUntil { harness.ports.created.first?.parked == 1 }
        let port = try XCTUnwrap(harness.ports.created.first)
        port.emit(.externalChange)
        port.releaseOne()
        let handle = try await opening.value
        XCTAssertEqual(harness.store.byIdentity[handle.identity]?.isUntouchedOpeningSnapshot, true)

        await harness.coordinator.setReadFailure(.notFound)
        port.emit(.externalChange)
        await waitUntil { harness.store.byIdentity[handle.identity]?.isUntouchedOpeningSnapshot == false }
        await waitUntil { harness.store.byIdentity[handle.identity]?.externalToken == nil }
        try await assertCloseRetainsDraft(harness, handle, source: "cached", port: port)
    }
}
