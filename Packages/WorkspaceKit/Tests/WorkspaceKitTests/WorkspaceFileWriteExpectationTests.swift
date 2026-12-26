import Foundation
@testable import WorkspaceKit
import XCTest

extension WorkspaceAnchoredFileSystemTests {
    func testMissingDestinationCannotOverwriteAFileCreatedAfterApproval() throws {
        let fixture = try makeWriteFixture(originalText: nil)
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let expectation = try WorkspaceNoFollowFileInspector.writeExpectation(at: fixture.location)
        XCTAssertEqual(expectation, .missing)
        let other = Data("other app".utf8)
        try other.write(to: fixture.destination, options: .withoutOverwriting)

        let outcome = WorkspaceNoFollowFileWriter.write(Data(), to: fixture.location, expecting: expectation)

        guard case .notCommitted = outcome else { return XCTFail("Unexpected outcome \(outcome)") }
        XCTAssertEqual(try Data(contentsOf: fixture.destination), other)
    }

    func testReplacementRequiresTheOriginalIdentityAndExactBytes() throws {
        for replaceIdentity in [false, true] {
            let fixture = try makeWriteFixture()
            defer { try? FileManager.default.removeItem(at: fixture.parent) }
            let original = Data([0xFF, 0x00, 0x01])
            let handle = try FileHandle(forWritingTo: fixture.destination)
            defer { try? handle.close() }
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: original)
            let expectation = try WorkspaceNoFollowFileInspector.writeExpectation(at: fixture.location)
            let identity = try XCTUnwrap(fixture.originalIdentity)
            XCTAssertEqual(expectation, .existingContent(
                identity,
                sha256Digest: WorkspaceAnchoredFileSystem.sha256Digest(original)
            ))
            let other = replaceIdentity ? original : Data([0xFF, 0x00, 0x02])
            if replaceIdentity {
                try other.write(to: fixture.destination, options: .atomic)
            } else {
                try handle.seek(toOffset: 0)
                try handle.write(contentsOf: other)
            }

            let outcome = WorkspaceNoFollowFileWriter.write(Data(), to: fixture.location, expecting: expectation)

            guard case let .notCommitted(result) = outcome else { return XCTFail("Unexpected outcome \(outcome)") }
            XCTAssertEqual(result.reason, replaceIdentity ? .changedIdentity : .changedContent)
            XCTAssertEqual(try Data(contentsOf: fixture.destination), other)
        }
    }

    func testSymlinkDoesNotAuthorizeCreatingOrReplacingAFile() throws {
        let fixture = try makeWriteFixture(originalText: nil)
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        try FileManager.default.createSymbolicLink(at: fixture.destination, withDestinationURL: fixture.outsideFile)
        XCTAssertThrowsError(try WorkspaceNoFollowFileInspector.writeExpectation(at: fixture.location))
    }
}
