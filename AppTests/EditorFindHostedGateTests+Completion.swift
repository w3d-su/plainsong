import AppKit
@testable import EditorKit
@testable import Plainsong
import XCTest

@MainActor
extension EditorFindHostedGateTests {
    func testHostedFindBarTakesReturnFromAnOpenCompletionList() async throws {
        try await checkCompletionHandoff(toSidebar: false)
    }

    func testHostedSidebarSearchTakesReturnFromAnOpenCompletionList() async throws {
        try await checkCompletionHandoff(toSidebar: true)
    }

    private func checkCompletionHandoff(toSidebar: Bool) async throws {
        let source = "Mood :sm"
        let fixture = try makeWorkspaceFixture(files: ["post.md": source])
        let appState = fixture.appState
        appState.setLayoutMode(.sourceOnly)
        appState.openExternalFile(fixture.root)
        try await waitUntil("workspace document opens") { appState.shownSession.text == source }
        let group = makeHostedWorkspaceGroup(fixture: fixture)
        let window = mountDesignatedKeyWorkspace(in: group, appState: appState)
        designateKeyWindow(window, in: group)
        try await waitUntil("the source editor mounts") { self.editorTextView(in: window) != nil }
        let view = try XCTUnwrap(editorTextView(in: window))
        let coordinator = try XCTUnwrap(editorCoordinator(in: window))
        XCTAssertTrue(window.makeFirstResponder(view))
        view.textSelection = NSRange(location: source.utf16.count, length: 0)
        view.complete(nil)
        try await waitUntil("the editor presents emoji suggestions") { view.isCompletionActive }
        let recent = coordinator.recentCompletionIDs

        if toSidebar {
            appState.focusWorkspaceSearch()
            try await waitUntil("workspace search receives the field editor") {
                WorkspaceSearchFieldFocus.isSearchFieldFirstResponder(in: window)
            }
        } else {
            openFindBar(appState, query: "")
            try await waitUntil("Find receives the field editor") {
                self.isFindFieldFirstResponder(in: window)
            }
        }
        XCTAssertFalse(window.firstResponder === view)
        XCTAssertFalse(view.isCompletionActive)
        XCTAssertNil(coordinator.completionRequest)

        let enter = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36
        ))
        NSApp.sendEvent(enter)
        XCTAssertEqual(view.text, source)
        XCTAssertEqual(appState.shownSession.text, source)
        XCTAssertEqual(coordinator.recentCompletionIDs, recent)
    }
}
