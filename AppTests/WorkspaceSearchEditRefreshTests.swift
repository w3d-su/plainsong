import Darwin
import Foundation
import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

/// Edit-driven search refresh waits for a typing pause and for the Search navigator
/// (`docs/decisions/2026-10-22-edit-driven-search-refresh-waits-for-a-pause.md`).
@MainActor
final class WorkspaceSearchEditRefreshTests: XCTestCase {
    func testEditsDoNotRestartTheSearchUntilTheyPause() async throws {
        let provider = ActiveSearchRefreshProvider()
        let fixture = try makeActiveSearchRefreshFixture(
            provider: provider,
            scanner: ActiveSearchRefreshScanner(),
            files: ["a.md": "saved"],
            currentPath: "a.md"
        )
        defer { cleanUpActiveSearchRefreshFixture(fixture) }
        let appState = fixture.appState
        appState.workspaceSearchEditRefresh.delayNanoseconds = 150_000_000
        appState.setWorkspaceSearchQuery(TextSearchQuery(pattern: "needle"))
        try await waitForActiveSearchRefresh("initial search") { provider.requests.count == 1 }
        let generation = appState.workspaceSearchState.queryGeneration

        appState.applyAuthorizedEditorText("needle one", to: appState.shownSession)
        appState.applyAuthorizedEditorText("needle two", to: appState.shownSession)

        // Typing neither replaces the search state nor restarts it.
        XCTAssertEqual(appState.workspaceSearchState.queryGeneration, generation)
        XCTAssertEqual(appState.workspaceSearchState.activeQuery?.pattern, "needle")
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(provider.requests.count, 1)

        try await waitForActiveSearchRefresh("one refresh after the pause") { provider.requests.count == 2 }
        XCTAssertEqual(provider.requests[1].dirtyOverlays.overlays.first?.text, "needle two")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(provider.requests.count, 2)
    }

    func testEditsWhileFilesShowsRefreshWhenSearchShowsAgain() async throws {
        let provider = ActiveSearchRefreshProvider()
        let fixture = try makeActiveSearchRefreshFixture(
            provider: provider,
            scanner: ActiveSearchRefreshScanner(),
            files: ["a.md": "saved"],
            currentPath: "a.md"
        )
        defer { cleanUpActiveSearchRefreshFixture(fixture) }
        let appState = fixture.appState
        appState.setWorkspaceSearchQuery(TextSearchQuery(pattern: "needle"))
        try await waitForActiveSearchRefresh("initial search") { provider.requests.count == 1 }

        appState.selectWorkspaceSidebarMode(.files)
        appState.applyAuthorizedEditorText("needle hidden", to: appState.shownSession)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(provider.requests.count, 1, "no search runs while Files is showing")
        XCTAssertTrue(appState.workspaceSearchEditRefresh.isPendingUntilSearchShows)

        appState.selectWorkspaceSidebarMode(.search)
        try await waitForActiveSearchRefresh("refresh when Search shows") { provider.requests.count == 2 }
        XCTAssertEqual(provider.requests[1].dirtyOverlays.overlays.first?.text, "needle hidden")
        XCTAssertFalse(appState.workspaceSearchEditRefresh.isPendingUntilSearchShows)
    }

    func testClearingTheQueryDropsAWaitingEditRefresh() async throws {
        let provider = ActiveSearchRefreshProvider()
        let fixture = try makeActiveSearchRefreshFixture(
            provider: provider,
            scanner: ActiveSearchRefreshScanner(),
            files: ["a.md": "saved"],
            currentPath: "a.md"
        )
        defer { cleanUpActiveSearchRefreshFixture(fixture) }
        let appState = fixture.appState
        appState.workspaceSearchEditRefresh.delayNanoseconds = 150_000_000
        appState.setWorkspaceSearchQuery(TextSearchQuery(pattern: "needle"))
        try await waitForActiveSearchRefresh("initial search") { provider.requests.count == 1 }

        // A refresh waiting for the typing pause.
        appState.applyAuthorizedEditorText("needle one", to: appState.shownSession)
        XCTAssertNotNil(appState.workspaceSearchEditRefresh.task)
        appState.clearWorkspaceSearch()
        XCTAssertNil(appState.workspaceSearchEditRefresh.task)

        // A refresh waiting for the Search navigator.
        appState.setWorkspaceSearchQuery(TextSearchQuery(pattern: "needle"))
        try await waitForActiveSearchRefresh("second search") { provider.requests.count == 2 }
        appState.selectWorkspaceSidebarMode(.files)
        appState.applyAuthorizedEditorText("needle two", to: appState.shownSession)
        XCTAssertTrue(appState.workspaceSearchEditRefresh.isPendingUntilSearchShows)
        appState.clearWorkspaceSearch()
        XCTAssertFalse(appState.workspaceSearchEditRefresh.isPendingUntilSearchShows)

        appState.selectWorkspaceSidebarMode(.search)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(provider.requests.count, 2, "a cleared query runs no edit refresh")
    }

    func testDirtySearchSurvivesCaseOnlyRootRename() async throws {
        let fixture = try dirtySearchFixture()
        defer { cleanUpActiveSearchRefreshFixture(fixture) }
        let root = fixture.rootURL
        let renamed = root.deletingLastPathComponent().appendingPathComponent(
            root.lastPathComponent.lowercased(), isDirectory: true
        )
        try XCTSkipUnless(renamed.path != root.path && access(renamed.path, F_OK) == 0,
                          "Requires a case-insensitive filesystem")
        XCTAssertEqual(rename(root.path, renamed.path), 0)
        try await assertOnlyDirtyTextIsSearched(in: fixture)
    }

    func testDirtySearchSurvivesSearchOnlyParent() async throws {
        try XCTSkipIf(geteuid() == 0, "Permissions do not bind root")
        let fixture = try dirtySearchFixture()
        defer { cleanUpActiveSearchRefreshFixture(fixture) }
        let folder = fixture.rootURL.appendingPathComponent("nested").path
        XCTAssertEqual(chmod(folder, 0o111), 0)
        defer { XCTAssertEqual(chmod(folder, 0o755), 0) }
        try await assertOnlyDirtyTextIsSearched(in: fixture)
    }

    func testDirtySearchSkipsAReplacementWithoutReadingItsText() async throws {
        let fixture = try dirtySearchFixture()
        defer { cleanUpActiveSearchRefreshFixture(fixture) }
        let file = fixture.rootURL.appendingPathComponent("nested/post.md")
        try FileManager.default.moveItem(at: file, to: fixture.rootURL.appendingPathComponent("moved.md"))
        try "disk-only".write(to: file, atomically: true, encoding: .utf8)
        let appState = fixture.appState
        appState.setWorkspaceSearchQuery(TextSearchQuery(pattern: "only"))
        try await waitForActiveSearchRefresh("search with a replacement") {
            appState.workspaceSearchState.phase == .completed
        }

        let state = appState.workspaceSearchState
        XCTAssertTrue(state.fileResults.isEmpty)
        XCTAssertEqual(state.skippedFiles, [.init(relativePath: "nested/post.md", reason: .unreadable)])
        XCTAssertEqual(state.summary?.readInstrumentation.diskReadCount, 0)
    }

    private func dirtySearchFixture() throws -> ActiveSearchRefreshFixture {
        let fixture = try makeActiveSearchRefreshFixture(
            provider: WorkspaceSearchService(),
            scanner: ActiveSearchRefreshScanner(),
            files: ["nested/post.md": "disk-only"],
            currentPath: "nested/post.md"
        )
        // Keep the installed snapshot and disk contents fixed while changing the namespace.
        let appState = fixture.appState
        appState.workspaceWatcher?.stop()
        appState.shownSession.replaceText("unsaved-only")
        appState.autosaveTask?.cancel()
        return fixture
    }

    private func assertOnlyDirtyTextIsSearched(in fixture: ActiveSearchRefreshFixture) async throws {
        let appState = fixture.appState
        let authority = try XCTUnwrap(appState.workspaceSearchRootAuthority)
        let captured = try await appState.workspaceSearchDirtyOverlays(rootAuthority: authority)
        XCTAssertEqual(captured.overlays.map(\.text), ["unsaved-only"])

        for query in ["disk-only", "unsaved-only"] {
            appState.setWorkspaceSearchQuery(TextSearchQuery(pattern: query))
            try await waitForActiveSearchRefresh("production search for \(query)") {
                appState.workspaceSearchState.phase == .completed
            }
            let state = appState.workspaceSearchState
            XCTAssertEqual(state.summary?.searchedFileCount, 1)
            XCTAssertEqual(state.summary?.skippedFileCount, 0)
            XCTAssertEqual(state.summary?.readInstrumentation.diskReadCount, 0)
            if query == "disk-only" {
                XCTAssertTrue(state.fileResults.isEmpty)
            } else {
                XCTAssertEqual(state.fileResults.map(\.relativePath), ["nested/post.md"])
                XCTAssertEqual(state.fileResults.first?.contentFingerprint, WorkspaceSearchContentFingerprint(
                    text: "unsaved-only"
                ))
            }
        }
        let file = fixture.rootURL.appendingPathComponent("nested/post.md")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "disk-only")
    }

    func testFileResultsStaySortedAndReplaceTheSamePath() {
        let appState = AppState(shouldRestoreLastOpenedFile: false)
        let paths = ["b/z.md", "a.md", "c.md", "b/a.md", "Z.md", "é.md", "a.md"]
        for (index, path) in paths.enumerated() {
            appState.applyWorkspaceSearchFileResult(WorkspaceSearchFileResult(
                relativePath: path,
                contentFingerprint: WorkspaceSearchContentFingerprint(text: "\(index)"),
                matches: [],
                isTruncated: false,
                fileAuthority: nil
            ))
        }

        let stored = appState.workspaceSearchState.fileResults
        XCTAssertEqual(stored.map(\.relativePath), ["Z.md", "a.md", "b/a.md", "b/z.md", "c.md", "é.md"])
        XCTAssertEqual(
            stored.first { $0.relativePath == "a.md" }?.contentFingerprint,
            WorkspaceSearchContentFingerprint(text: "6"),
            "a later result for the same path replaces the earlier one"
        )
    }
}
