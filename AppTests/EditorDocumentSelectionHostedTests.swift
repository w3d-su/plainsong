import AppKit
@testable import EditorKit
import Foundation
@testable import Plainsong
import XCTest

/// Two files opened one after the other in the production window, which keeps its editor view.
@MainActor
extension EditorFindHostedGateTests {
    func testHostedFileSwitchKeepsEachFilesOwnSelection() async throws {
        let hosted = try await makeHostedEditorWorkspace(
            source: "abc hit def", filename: "a.md", assets: ["b.md": Data("abc SUN def".utf8)]
        )
        let app = hosted.appState
        let editor = try hostedEditor(hosted)
        let first = app.shownSession
        let word = NSRange(location: 4, length: 3)

        editor.textSelection = word
        try await openFile("b.md", in: hosted)
        XCTAssertTrue(try hostedEditor(hosted) === editor, "A new editor view would have no selection to carry over")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 0))
        XCTAssertTrue(hosted.window.makeFirstResponder(editor))
        editor.insertText("X", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(app.shownSession.text, "Xabc SUN def")

        try await openFile("a.md", in: hosted)
        XCTAssertTrue(app.shownSession === first)
        XCTAssertEqual(editor.selectedRange(), word)
        XCTAssertEqual(first.text, "abc hit def")
    }

    private func openFile(_ name: String, in hosted: HostedReplaceWorkspace) async throws {
        let app = hosted.appState
        app.workspaceWatcher?.stop()
        // A file cannot be opened while the folder is being read.
        try await waitUntil("the folder is read") {
            app.workspaceInstalledCaptureGeneration == app.workspaceGeneration
        }
        app.openWorkspaceFile(hosted.fixture.root.appendingPathComponent(name))
        try await waitUntil("the editor holds \(name)") {
            guard app.shownSession.fileURL?.lastPathComponent == name,
                  let bindingID = app.registeredEditorDocumentBindingID(for: app.shownSession)
            else { return false }
            return self.editorCoordinator(in: hosted.window)?.installedDocument.installedBindingID == bindingID
                && self.editorTextView(in: hosted.window)?.text == app.shownSession.text
        }
    }
}
