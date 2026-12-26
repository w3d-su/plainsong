import Combine
import EditorKit
import Foundation
@testable import MarkdownCore
@testable import Plainsong
import XCTest

/// Typing while Find keeps a query (`docs/editor-find-gates.md` F4). Every `AppState` publish updates the
/// whole window, so behind a closed bar a key may publish only what the editor still has to cancel.
@MainActor
final class EditorFindTypingUpdateTests: XCTestCase {
    // MARK: - Publishes

    func testTypingBehindAClosedBarPublishesNothing() async throws {
        let appState = try await makeAppState(text: "hit one hit two")
        appState.closeEditorFindBar()
        let command = appState.editorNavigationCommand
        let publishes = PublishCounter(appState)

        for total in 3 ... 5 {
            type(" hit", in: appState)
            try await waitForMatches(total, in: appState)
        }

        XCTAssertEqual(publishes.count, 0, "nothing in the window shows the counter, the highlight or a cancel")
        XCTAssertEqual(appState.editorNavigationCommand, command)
    }

    /// Fewer cancels alone would slow typing down. Find waits 150 ms before it counts again, and the wait starts
    /// after the window update of the key. Without that update the counter comes back earlier, just before the
    /// next key, which then has to clear it again. Measure before lowering this number.
    func testTypingWithTheBarOpenPublishesTheCancelsAndTheCounter() async throws {
        let appState = try await makeAppState(text: "hit one hit two")
        type(" hit", in: appState)
        try await waitForMatches(3, in: appState)
        let publishes = PublishCounter(appState)

        for total in 4 ... 6 {
            type(" hit", in: appState)
            try await waitForMatches(total, in: appState)
            XCTAssertEqual(appState.editorFindHost.ui.matchCounterText, "1 / \(total)")
        }

        XCTAssertEqual(publishes.count, 12, "each key cancels twice, clears the counter and fills it")
    }

    // MARK: - Fences

    func testTypingCancelsANavigationTheEditorMayNotHaveApplied() async throws {
        let appState = try await makeAppState(text: "hit one hit two")
        appState.closeEditorFindBar()
        let navigation = try findNext(in: appState)

        type(" hit", in: appState)

        assertChannelCancels(navigation, in: appState)
    }

    /// An edit also cancels without Find. Nothing is edited here, so only Find's own cancel can do it.
    func testGivingUpTheNavigationBehindAClosedBarCancelsIt() async throws {
        let appState = try await makeAppState(text: "hit one hit two")
        appState.closeEditorFindBar()
        let navigation = try findNext(in: appState)

        appState.yieldEditorFindNavigation(caretAnchorUTF16: nil)

        XCTAssertFalse(appState.editorFindHost.ui.isBarVisible)
        assertChannelCancels(navigation, in: appState)
    }

    /// The document does not change here either.
    func testReopeningTheBarCancelsANavigationTheEditorMayNotHaveApplied() async throws {
        let appState = try await makeAppState(text: "hit one hit two")
        appState.closeEditorFindBar()
        let navigation = try findNext(in: appState)

        appState.showOrRefocusEditorFind()

        assertChannelCancels(navigation, in: appState)
    }

    func testEveryKeySupersedesEarlierFindNavigations() async throws {
        let appState = try await makeAppState(text: "hit one hit two")
        appState.closeEditorFindBar()

        for total in 3 ... 5 {
            let issued = appState.editorNavigationGeneration
            type(" hit", in: appState)
            let fence = try XCTUnwrap(appState.editorFindHost.lastPublishedFindNavigationID)
            XCTAssertGreaterThan(fence, issued, "a navigation issued before the key must stay off the channel")
            try await waitForMatches(total, in: appState)
        }
    }

    // MARK: - What the window shows afterwards

    func testReopeningTheBarShowsTheTextTypedBehindIt() async throws {
        let appState = try await makeAppState(text: "hit one hit two")
        appState.closeEditorFindBar()
        type(" hit", in: appState)
        try await waitForMatches(3, in: appState)
        XCTAssertNil(appState.editorFindMatchHighlight)
        let publishes = PublishCounter(appState)

        appState.showOrRefocusEditorFind()
        try await waitForMatches(3, in: appState)

        XCTAssertGreaterThan(publishes.count, 0)
        XCTAssertEqual(appState.editorFindHost.ui.matchCounterText, "1 / 3")
        XCTAssertEqual(appState.editorFindMatchHighlight?.matches, [
            NSRange(location: 0, length: 3), NSRange(location: 8, length: 3), NSRange(location: 16, length: 3),
        ])
    }

    /// The query field can hand over its last text after the bar closed, and ⌘F does not run an empty query.
    func testReopeningTheBarShowsNoCounterForAQueryClearedBehindIt() async throws {
        let appState = try await makeAppState(text: "hit one hit two")
        XCTAssertEqual(appState.editorFindHost.ui.matchCounterText, "1 / 2")
        appState.closeEditorFindBar()
        appState.handleEditorFindQueryTextChange("")

        appState.showOrRefocusEditorFind()

        XCTAssertEqual(appState.editorFindHost.ui.matchCounterText, "")
        XCTAssertFalse(appState.editorFindHost.ui.hasActiveQuery)
        XCTAssertNil(appState.editorFindMatchHighlight)
    }

    /// The editor takes text from elsewhere on the next window update and drops a key typed before it.
    func testTextFromElsewhereStillPublishesAtOnce() async throws {
        let appState = try await makeAppState(text: "hit one hit two")
        appState.closeEditorFindBar()
        type(" hit", in: appState)
        try await waitForMatches(3, in: appState)
        let before = try XCTUnwrap(appState.editorNavigationCommand?.id)
        let publishes = PublishCounter(appState)

        appState.replaceDocumentText("hit six hit two hit")

        XCTAssertGreaterThan(publishes.count, 0)
        guard case let .cancel(id)? = appState.editorNavigationCommand else {
            return XCTFail("text from elsewhere must cancel on the shared channel")
        }
        XCTAssertGreaterThan(id, before)
        cancelOtherWork(in: appState)
    }

    // MARK: - Fixture

    /// An `AppState` whose open bar has counted both matches of "hit". The document already has unsaved
    /// edits, so typing does not change `isDirty`.
    private func makeAppState(text: String) async throws -> AppState {
        let session = DocumentSession(
            text: text,
            url: URL(fileURLWithPath: "/tmp/plainsong-find-typing-\(UUID().uuidString).md"),
            fileKind: .markdown,
            isDirty: true
        )
        let appState = AppState(shownSession: session, shouldRestoreLastOpenedFile: false)
        appState.editorFindHost.controller.debounceNanoseconds = 0
        appState.editorFindHost.commandContextOverride = true
        appState.showOrRefocusEditorFind()
        appState.handleEditorFindQueryTextChange("hit")
        try await waitForMatches(2, in: appState)
        return appState
    }

    /// Adds text the way the editor publishes typed text, without the work other features start for it.
    private func type(_ text: String, in appState: AppState) {
        let session = appState.shownSession
        appState.applyAuthorizedEditorText(session.text + text, to: session)
        cancelOtherWork(in: appState)
    }

    /// ⌘G. Returns the navigation it publishes.
    private func findNext(in appState: AppState) throws -> EditorNavigationRequest {
        appState.editorFindNext()
        var navigation: EditorNavigationRequest?
        if case let .navigate(request)? = appState.editorNavigationCommand { navigation = request }
        return try XCTUnwrap(navigation, "⌘G must publish a navigation")
    }

    private func assertChannelCancels(_ navigation: EditorNavigationRequest, in appState: AppState) {
        guard case let .cancel(id)? = appState.editorNavigationCommand else {
            return XCTFail("the shared channel must cancel the navigation")
        }
        XCTAssertGreaterThan(id, navigation.id)
    }

    private func cancelOtherWork(in appState: AppState) {
        appState.shownSession.statisticsTask?.cancel()
        appState.autosaveTask?.cancel()
        appState.completionWorkspaceTask?.cancel()
    }

    private func waitForMatches(_ total: Int, in appState: AppState) async throws {
        let controller = appState.editorFindHost.controller
        let deadline = Date().addingTimeInterval(5)
        while controller.session?.total != total, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(controller.session?.total, total)
    }
}

/// Counts `AppState` publishes from its creation on.
@MainActor
private final class PublishCounter {
    private(set) var count = 0
    private var probe: AnyCancellable?

    init(_ appState: AppState) {
        probe = appState.objectWillChange.sink { [weak self] _ in self?.count += 1 }
    }
}
