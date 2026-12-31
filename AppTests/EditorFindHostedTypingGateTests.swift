import AppKit
import Combine
@testable import EditorKit
import Foundation
@testable import MarkdownCore
@testable import Plainsong
import XCTest

/// F4 on the production `WorkspaceWindow`: native edits while Find keeps a query. A key updates the window
/// only for an open bar or for a navigation the editor has yet to cancel, and a stale navigation never moves
/// the caret.
@MainActor
extension EditorFindHostedGateTests {
    func testHostedTypingBehindAClosedFindBarPublishesNothing() async throws {
        let hosted = try await makeHostedFindWorkspace(source: "hit one hit two\n")
        let appState = hosted.appState
        appState.closeEditorFindBar()
        // The first key also marks the document as edited.
        try typeAtEnd("x", in: hosted)
        try await waitForFindToSettle(total: 2, in: appState)
        await waitForFolderToSettle(in: appState)
        let command = appState.editorNavigationCommand
        var publishCount = 0
        let probe = appState.objectWillChange.sink { _ in publishCount += 1 }
        defer { probe.cancel() }

        for total in 3 ... 5 {
            try typeAtEnd(" hit", in: hosted)
            try await waitForFindToSettle(total: total, in: appState)
        }

        XCTAssertEqual(publishCount, 0, "no key may update the window: nothing in it shows Find")
        XCTAssertEqual(appState.editorNavigationCommand, command)
    }

    func testHostedKeyCancelsAFindNavigationTheEditorHasNotAppliedYet() async throws {
        let source = "hit one hit two\n"
        let hosted = try await makeHostedFindWorkspace(source: source)
        let appState = hosted.appState
        appState.closeEditorFindBar()
        let coordinator = try XCTUnwrap(editorCoordinator(in: hosted.window))

        // ⌘G and the key share one main-actor turn, so the window has not handed the navigation over.
        let stale = try publishFindStep(appState, expecting: matchRanges(of: "hit", in: source)[1])
        let caret = try typeAtEnd("x", in: hosted)
        let cancelID = try XCTUnwrap(assertSharedChannelCancels(stale, appState))

        try await waitUntil("the editor observes the cancel") {
            (coordinator.navigationState.highestObservedCommandID ?? 0) >= cancelID
        }
        try await assertRemains("the caret stays after the typed text") {
            self.appliedRange(in: hosted.window) == caret && coordinator.navigationState.pendingRequest == nil
        }
    }

    func testHostedKeyDropsAFindNavigationStillComputing() async throws {
        let hosted = try await makeHostedFindWorkspace(source: "hit one hit two\n")
        let appState = hosted.appState
        let controller = appState.editorFindHost.controller
        let hold = EditorFindMatchHold()
        controller.testMatchHold = hold
        defer { hold.release() }
        appState.handleEditorFindQueryTextChange("hit")
        appState.stepEditorFindFromBarControl(.next)
        try await waitUntil("the match is computing") { hold.waiterCount == 1 }
        let droppedBefore = controller.droppedStaleMatchCount

        let caret = try typeAtEnd("x", in: hosted)
        hold.release()

        try await waitForFindToSettle(total: 2, in: appState)
        try await waitUntil("the match for the old text is dropped") {
            controller.droppedStaleMatchCount > droppedBefore
        }
        let coordinator = try XCTUnwrap(editorCoordinator(in: hosted.window))
        try await assertRemains("the caret stays after the typed text") {
            self.appliedRange(in: hosted.window) == caret && coordinator.navigationState.pendingRequest == nil
        }
    }

    func testHostedFindNextStillReachesTheEditorAfterTypingBehindAClosedBar() async throws {
        let hosted = try await makeHostedFindWorkspace(source: "hit one hit two\n")
        let appState = hosted.appState
        let controller = appState.editorFindHost.controller
        appState.closeEditorFindBar()

        for total in 3 ... 4 {
            try typeAtEnd("hit three\n", in: hosted)
            try await waitForFindToSettle(total: total, in: appState)
            appState.editorFindNext()
            let match = try XCTUnwrap(controller.session?.currentMatch?.range)
            try await waitUntil("⌘G selects a match of the kept query in the edited text") {
                self.appliedRange(in: hosted.window) == match
            }
        }
        XCTAssertFalse(appState.editorFindHost.ui.isBarVisible)
        XCTAssertEqual(appState.editorFindHost.ui.queryText, "hit")
    }

    func testHostedReopenedFindBarHighlightsTheTextTypedBehindIt() async throws {
        let hosted = try await makeHostedFindWorkspace(source: "hit one hit two\n")
        let appState = hosted.appState
        let coordinator = try XCTUnwrap(editorCoordinator(in: hosted.window))
        appState.closeEditorFindBar()
        try await waitUntil("closing the bar clears the highlight") { coordinator.appliedFindMatchHighlight == nil }
        try typeAtEnd("hit three\n", in: hosted)
        try await waitForFindToSettle(total: 3, in: appState)
        XCTAssertNil(coordinator.appliedFindMatchHighlight)

        appState.showOrRefocusEditorFind()

        let ranges = matchRanges(of: "hit", in: appState.shownSession.text)
        XCTAssertEqual(ranges.count, 3)
        try await waitUntil("the reopened bar highlights every match of the edited text") {
            self.findQueryField(in: hosted.window) != nil
                && coordinator.appliedFindMatchHighlight?.matches == ranges
                && appState.editorFindHost.ui.matchCounterText.hasSuffix(" / 3")
        }
    }

    /// The Inspector's path. Only Find's cancel updates the window here, and the editor drops a key typed
    /// before it takes the new text.
    func testHostedTextFromElsewhereReachesTheEditorWhileFindKeepsAQuery() async throws {
        let hosted = try await makeHostedFindWorkspace(source: "---\ndate: 2026-12-24\n---\nhit one hit two\n")
        let appState = hosted.appState
        let coordinator = try XCTUnwrap(editorCoordinator(in: hosted.window))
        appState.closeEditorFindBar()
        let highlighted = coordinator.lastAppliedHighlightRevision
        try typeAtEnd("x", in: hosted)
        try await waitForFindToSettle(total: 2, in: appState)
        await waitForFolderToSettle(in: appState)
        // Highlighting updates the editor too when it ends, and brings the newest text along.
        try await waitUntil("the typed key is highlighted") {
            coordinator.lastAppliedHighlightRevision != highlighted
        }
        let edited = appState.shownSession.text.replacingOccurrences(of: "2026-12-24", with: "2026-12-25")

        appState.replaceDocumentText(edited)
        // The word count would update the window too, 300 ms later.
        appState.shownSession.statisticsTask?.cancel()

        try await waitUntil("the editor shows the new date") {
            self.editorTextView(in: hosted.window)?.text == edited
        }
        try typeAtEnd("y", in: hosted)
        XCTAssertEqual(appState.shownSession.text, edited + "y")
    }

    // MARK: - Fixture

    /// A hosted editor with keyboard focus, whose open bar has selected the first match of "hit".
    private func makeHostedFindWorkspace(source: String) async throws -> HostedReplaceWorkspace {
        let hosted = try await makeHostedEditorWorkspace(source: source)
        openFindBar(hosted.appState, query: "hit")
        try await focusEditorOnCurrentMatch(hosted, window: hosted.window)
        return hosted
    }

    /// Types at the end of the document and returns the caret the editor leaves there. The word count is
    /// not under test, and its refresh publishes too.
    @discardableResult
    private func typeAtEnd(_ text: String, in hosted: HostedReplaceWorkspace) throws -> NSRange {
        let editor = try hostedEditor(hosted)
        let session = hosted.appState.shownSession
        let source = session.text
        editor.textSelection = NSRange(location: source.utf16.count, length: 0)
        editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        session.statisticsTask?.cancel()
        XCTAssertEqual(session.text, source + text)
        let caret = NSRange(location: (source + text).utf16.count, length: 0)
        XCTAssertEqual(editor.selectedRange(), caret)
        return caret
    }

    /// Waits for the folder read and the completion refresh: each may publish once when it finishes.
    private func waitForFolderToSettle(in appState: AppState) async {
        await appState.workspaceReloadTask?.value
        await appState.completionWorkspaceTask?.value
    }

    /// Waits until Find has counted the matches in the text the document has now.
    private func waitForFindToSettle(total: Int, in appState: AppState) async throws {
        let controller = appState.editorFindHost.controller
        try await waitUntil("Find counts \(total) matches in the edited text") {
            controller.session?.total == total
                && controller.documentBinding.revision == UInt64(appState.shownSession.version)
        }
    }
}
