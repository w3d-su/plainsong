import AppKit
@testable import EditorKit
@testable import Plainsong
import XCTest

@MainActor
extension AppBackedEditorPerformanceTests {
    func testHostedTypingSchedulesOneHighlightForAnUnchangedViewport() async throws {
        let paragraph = "An ordinary paragraph with enough words to fill a line.\n"
        let source = String(repeating: paragraph, count: 500)
        let app = try await makeAppFixture(
            source: source,
            directoryPrefix: "HostedHighlightScheduling",
            fileName: "plain.md"
        )
        defer { tearDownAppFixture(app) }
        let editor = app.editor
        let view = editor.textView
        XCTAssertTrue(editor.window.makeFirstResponder(view))
        let range = NSRange(location: 5 * paragraph.utf16.count + 4, length: 1)
        view.textSelection = NSRange(location: range.location, length: 0)
        let initial = try await waitForHighlight(in: editor, after: nil)

        // Prime the visible range. The initial viewport can expand after the first edit.
        view.insertText("x", replacementRange: range)
        let before = try await waitForHighlight(in: editor, after: initial)
        let viewport = editor.coordinator.lastVisibleTextRange
        view.insertText("y", replacementRange: range)
        let after = try await waitForHighlight(in: editor, after: before)

        XCTAssertEqual(editor.coordinator.lastVisibleTextRange, viewport)
        XCTAssertEqual(after, before + 1)
        XCTAssertEqual(app.session.text, (source as NSString).replacingCharacters(in: range, with: "y"))
        XCTAssertEqual(app.session.version, 2)
    }

    private func waitForHighlight(in fixture: Fixture, after revision: Int?) async throws -> Int {
        let deadline = ContinuousClock.now + .seconds(5)
        while fixture.coordinator.lastAppliedHighlightRevision == revision, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let applied = try XCTUnwrap(fixture.coordinator.lastAppliedHighlightRevision)
        XCTAssertNotEqual(applied, revision)
        return applied
    }
}
