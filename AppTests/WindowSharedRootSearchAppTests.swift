import Combine
import Foundation
import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

/// An edit in one window refreshes the search of every window on the same folder, after the
/// typing pause, without publishing those windows for each key
/// (`docs/decisions/2026-12-27-edits-refresh-search-in-every-window-on-the-folder.md`).
/// The watcher is stopped and autosave waits 30 s, so nothing else can refresh a search.
@MainActor
final class WindowSharedRootSearchAppTests: SharedRootAppTestCase {
    private let editDelay: UInt64 = 150_000_000

    func testAnEditRefreshesTheSearchInBothWindows() async throws {
        let root = try await openPairShowingA()
        try await search("alpha", in: primary, finds: ["a.md"])
        try await search("alpha", in: second, finds: ["a.md"])
        let firstGeneration = primary.workspaceSearchState.queryGeneration
        let secondGeneration = second.workspaceSearchState.queryGeneration

        primary.applyAuthorizedEditorText("omega text", to: primary.shownSession)

        try await waitUntil("the window with the edit drops the match") { self.finds([], in: self.primary) }
        try await waitUntil("the other window drops the match") { self.finds([], in: self.second) }
        XCTAssertEqual(primary.workspaceSearchState.queryGeneration, firstGeneration + 1)
        XCTAssertEqual(second.workspaceSearchState.queryGeneration, secondGeneration + 1)
        XCTAssertTrue(primary.shownSession.isDirty)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.md"), encoding: .utf8), "alpha text")
    }

    func testAnEditRefreshesTheOtherWindowWhenOnlyItIsSearching() async throws {
        _ = try await openPairShowingA()
        try await search("omega", in: second, finds: [])
        let generation = primary.workspaceSearchQueryGeneration

        primary.applyAuthorizedEditorText("omega text", to: primary.shownSession)

        try await waitUntil("the searching window finds the unsaved text") { self.finds(["a.md"], in: self.second) }
        XCTAssertNil(primary.workspaceSearchState.activeQuery)
        XCTAssertNil(primary.workspaceSearchEditRefresh.task, "a window without a query schedules nothing")
        XCTAssertFalse(primary.workspaceSearchEditRefresh.isPendingUntilSearchShows)
        XCTAssertEqual(primary.workspaceSearchQueryGeneration, generation)
    }

    func testAnEditWaitsForSearchToShowInTheOtherWindow() async throws {
        _ = try await openPairShowingA()
        try await search("alpha", in: second, finds: ["a.md"])
        second.selectWorkspaceSidebarMode(.files)
        let generation = second.workspaceSearchState.queryGeneration

        primary.applyAuthorizedEditorText("omega text", to: primary.shownSession)

        XCTAssertTrue(second.workspaceSearchEditRefresh.isPendingUntilSearchShows)
        XCTAssertNil(second.workspaceSearchEditRefresh.task)
        try await Task.sleep(nanoseconds: editDelay * 2)
        XCTAssertEqual(second.workspaceSearchState.queryGeneration, generation, "no search runs behind Files")

        second.selectWorkspaceSidebarMode(.search)
        try await waitUntil("showing Search runs the refresh") { self.finds([], in: self.second) }
        XCTAssertEqual(second.workspaceSearchState.queryGeneration, generation + 1)
    }

    func testTypingPublishesNothingInTheOtherWindowAndRefreshesItOnce() async throws {
        _ = try await openPairShowingA()
        try await search("alpha", in: second, finds: ["a.md"])
        let generation = second.workspaceSearchState.queryGeneration
        var windowPublishes = 0
        var searchPublishes = 0
        let windowProbe = second.objectWillChange.sink { windowPublishes += 1 }
        let searchProbe = second.windowState.workspaceSearchStore.objectWillChange.sink { searchPublishes += 1 }
        defer {
            windowProbe.cancel()
            searchProbe.cancel()
        }

        for index in 0 ..< 200 {
            primary.applyAuthorizedEditorText("omega \(index)", to: primary.shownSession)
        }

        XCTAssertEqual(windowPublishes, 0)
        XCTAssertEqual(searchPublishes, 0)
        XCTAssertEqual(second.workspaceSearchState.queryGeneration, generation)
        try await waitUntil("the pause refreshes the search") { self.finds([], in: self.second) }
        try await Task.sleep(nanoseconds: editDelay * 2)
        XCTAssertEqual(second.workspaceSearchState.queryGeneration, generation + 1, "one refresh for the burst")
        XCTAssertEqual(windowPublishes, 0)
    }

    func testAnEditLeavesTheSearchOfAnotherFolderAlone() async throws {
        _ = try await openPairShowingA()
        let elsewhere = try makeRoot("elsewhere")
        let third = primary.makeSiblingFacade(admitsFileOperations: true)
        defer { third.workspaceWatcher?.stop() }
        try await open(third, root: elsewhere)
        try await search("alpha", in: third, finds: ["a.md"])
        let state = third.workspaceSearchState

        primary.applyAuthorizedEditorText("omega text", to: primary.shownSession)

        XCTAssertNil(third.workspaceSearchEditRefresh.task)
        try await Task.sleep(nanoseconds: editDelay * 2)
        XCTAssertEqual(third.workspaceSearchState, state)
    }

    /// Reload discards unsaved text and writes nothing, so no folder event follows it.
    func testReloadRefreshesTheSearchInTheOtherWindow() async throws {
        let root = try await openPairShowingA()
        let session = primary.shownSession
        primary.applyAuthorizedEditorText("omega text", to: session)
        try await search("omega", in: primary, finds: ["a.md"])
        try await search("omega", in: second, finds: ["a.md"])
        let stateURL = try XCTUnwrap(primary.sessionStateURL(for: session))
        let handle = try FileHandle(forWritingTo: root.appendingPathComponent("a.md"))
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("gamma text".utf8))
        try handle.close()
        primary.pendingExternalTexts[stateURL] = "gamma text"
        primary.externalChangePrompt = AppState.ExternalChangePrompt(fileURL: stateURL)

        primary.reloadExternallyChangedFile()

        try await waitUntil("the document reloads") { session.text == "gamma text" && !session.isDirty }
        try await waitUntil("the window that reloaded drops the match") { self.finds([], in: self.primary) }
        try await waitUntil("the other window drops the discarded text") { self.finds([], in: self.second) }
    }

    // MARK: - Helpers

    /// Both windows on one folder: the first shows a.md, the second b.md.
    private func openPairShowingA() async throws -> URL {
        let root = try makeRoot("blog")
        try await openPair(root: root)
        primary.preferences.setAutosaveIntervalSeconds(30)
        primary.openWorkspaceFile(root.appendingPathComponent("a.md"))
        second.openWorkspaceFile(root.appendingPathComponent("b.md"))
        try await waitUntil("each window shows its document") {
            self.primary.shownSession.fileURL?.lastPathComponent == "a.md"
                && self.second.shownSession.fileURL?.lastPathComponent == "b.md"
        }
        return root
    }

    private func search(_ pattern: String, in facade: AppState, finds paths: [String]) async throws {
        facade.workspaceSearchEditRefresh.delayNanoseconds = editDelay
        facade.selectWorkspaceSidebarMode(.search)
        facade.setWorkspaceSearchQuery(TextSearchQuery(pattern: pattern))
        try await waitUntil("the search for \(pattern) finishes") { self.finds(paths, in: facade) }
    }

    private func finds(_ paths: [String], in facade: AppState) -> Bool {
        facade.workspaceSearchState.phase == .completed
            && facade.workspaceSearchState.fileResults.map(\.relativePath) == paths
    }
}
