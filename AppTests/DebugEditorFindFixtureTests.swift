import Foundation
@testable import Plainsong
import XCTest

final class DebugEditorFindFixtureTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DebugEditorFindFixtureTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testCreateWritesDeterministicFixtureAndVerifiesRemoval() throws {
        let fixture = try DebugEditorFindFixture.create(
            identifier: "f9-smoke-1",
            fixturesRootOverride: root
        )
        let sourceURL = fixture.workspaceURL.appendingPathComponent("editor-find.md")
        let content = try String(contentsOf: sourceURL, encoding: .utf8)
        XCTAssertTrue(content.contains("needle one"))
        XCTAssertTrue(content.contains("CASEPROBE"))
        XCTAssertTrue(content.contains("headwordprobe"))

        XCTAssertThrowsError(try DebugEditorFindFixture.create(
            identifier: "f9-smoke-1",
            fixturesRootOverride: root
        ))

        try fixture.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.workspaceURL.path))
        try fixture.remove() // Idempotent after verified removal.
    }

    func testIdentifierValidationAndCleanupHandshakeHelpers() throws {
        XCTAssertEqual(try DebugEditorFindFixture.validatedIdentifier("f9-abc_123"), "f9-abc_123")
        XCTAssertThrowsError(try DebugEditorFindFixture.validatedIdentifier("bad-id"))
        XCTAssertThrowsError(try DebugEditorFindFixture.validatedIdentifier("f9-../escape"))
        XCTAssertEqual(
            DebugEditorFindFixture.cleanupReceipt(identifier: "f9-1", token: "tok"),
            "removed:f9-1:tok"
        )
        XCTAssertTrue(DebugEditorFindFixture.cleanupRequestMatches(
            fixtureIdentifier: "f9-1",
            cleanupToken: "tok",
            request: "quit:f9-1:tok"
        ))
        XCTAssertFalse(DebugEditorFindFixture.cleanupRequestMatches(
            fixtureIdentifier: "f9-1",
            cleanupToken: "",
            request: "quit:f9-1:"
        ))
    }

    func testCreateCleansUpStaleFixturesWhilePreservingFreshOnes() throws {
        let stale = try DebugEditorFindFixture.create(identifier: "f9-stale", fixturesRootOverride: root)
        let fresh = try DebugEditorFindFixture.create(identifier: "f9-fresh", fixturesRootOverride: root)
        let now = Date()
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-DebugEditorFindFixture.staleFixtureAge - 10)],
            ofItemAtPath: stale.workspaceURL.path
        )

        let created = try DebugEditorFindFixture.create(
            identifier: "f9-current",
            now: now,
            fixturesRootOverride: root
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.workspaceURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.workspaceURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: created.workspaceURL.path))
    }
}
