import AppKit
@testable import EditorKit
@testable import MarkdownCore
@testable import Plainsong
import XCTest

@MainActor
extension EditorFindHostedGateTests {
    /// The editor takes the Inspector's text when the session publishes. A date's next day keeps the word
    /// and character counts, so in an edited document only the count itself can announce it. Until the
    /// editor holds the new text, it refuses a key.
    func testHostedEditorShowsAnInspectorEditThatKeepsTheCounts() async throws {
        func source(_ day: Int) -> String {
            "---\ndate: 2026-12-\(day)\n---\nalpha\n"
        }
        let hosted = try await makeHostedEditorWorkspace(source: source(23)) // Autosaves after 30 s.
        let appState = hosted.appState
        let session = appState.shownSession
        let editor = try hostedEditor(hosted)
        await appState.completionWorkspaceTask?.value

        appState.replaceDocumentText(source(24), in: session)
        try await waitUntil("the first edit shows") { editor.text == source(24) }
        // Let the first edit's count and highlight finish, because either one updates the editor.
        try await Task.sleep(nanoseconds: 800_000_000)
        appState.replaceDocumentText(source(25), in: session)
        try await waitUntil("the second edit shows") { editor.text == source(25) }
        XCTAssertTrue(session.isDirty, "no save announced it")

        editor.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(session.text.count, source(25).count + 1)
        XCTAssertEqual(editor.text, session.text)
    }
}
