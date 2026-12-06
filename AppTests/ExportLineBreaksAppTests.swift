import Foundation
@testable import Plainsong
import PreviewKit
import XCTest

/// Settings › Preview › Line breaks reaches the export controller (project-reference.md §11).
/// PDF and Print render through the same offscreen controller setup as HTML.
@MainActor
extension ExportHTMLCommandAppTests {
    func testHTMLExportShowsSingleLineBreaksOnlyWhenTheSettingPreservesThem() async throws {
        let text = "# Line breaks\n\nFirst line\nsecond line\n\n```text\ncode one\ncode two\n```\n"
        let fixture = try makeFixture(text: text)
        for lineBreaks in PreviewLineBreaks.allCases {
            fixture.appState.preferences.setPreviewLineBreaks(lineBreaks)
            let snapshot = try fixture.appState.captureExportHTMLSnapshot().get()
            XCTAssertEqual(snapshot.lineBreaks, lineBreaks)

            let destination = fixture.exportsDirectory.appendingPathComponent("\(lineBreaks.rawValue).html")
            fixture.appState.exportHTMLOperations.destinationChooser = { _ in destination }
            try await XCTUnwrap(fixture.appState.exportCurrentDocumentAsHTML()).value
            let html = try String(contentsOf: destination, encoding: .utf8)
            XCTAssertEqual(html.contains("First line<br>"), lineBreaks == .preserve, lineBreaks.rawValue)
            XCTAssertTrue(html.contains("second line"), lineBreaks.rawValue)
            XCTAssertFalse(html.contains("code one<br>"), "Code keeps its line endings")
        }
        XCTAssertEqual(
            try String(contentsOf: fixture.root.appendingPathComponent("post.md"), encoding: .utf8),
            text,
            "The setting never changes the source"
        )
    }
}
