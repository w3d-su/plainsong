import AppKit
import Combine
import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

/// Small updates that run often: they may not invalidate the window or repeat work.
@MainActor
final class AppStateUpdateTests: XCTestCase {
    func testStatisticsRefreshDoesNotInvalidateAppState() {
        let session = DocumentSession(text: "alpha\n", fileKind: .markdown)
        let primary = AppState(shownSession: session, shouldRestoreLastOpenedFile: false, userDefaults: makeDefaults())
        var appPublishes = 0
        let cancellable = primary.objectWillChange.sink { _ in appPublishes += 1 }
        defer { cancellable.cancel() }

        session.applyStatistics(TextStatistics(text: "alpha\nbeta\ngamma\n"))
        XCTAssertEqual(appPublishes, 0, "Statistics updates must only invalidate WorkspaceStatusBar")
    }

    func testSkippedFilesOfASearchStaySortedWithOneEntryEach() {
        let primary = AppState(shouldRestoreLastOpenedFile: false, userDefaults: makeDefaults())
        primary.applyWorkspaceSearchSkippedFile(.init(relativePath: "z.md", reason: .oversized(byteCount: 9999)))
        primary.applyWorkspaceSearchSkippedFile(.init(relativePath: "a.md", reason: .disappeared))
        primary.applyWorkspaceSearchSkippedFile(.init(relativePath: "m.md", reason: .unreadable))
        primary.applyWorkspaceSearchSkippedFile(.init(relativePath: "a.md", reason: .invalidUTF8))

        XCTAssertEqual(
            primary.workspaceSearchState.skippedFiles.map(\.relativePath),
            ["a.md", "m.md", "z.md"]
        )
        XCTAssertEqual(primary.workspaceSearchState.skippedFiles.first?.reason, .invalidUTF8)
    }

    func testFindingAFindBarControlAsksEachViewOnce() {
        let views = (0 ..< 16).map { _ in LookupCountingView() }
        for (parent, child) in zip(views, views.dropFirst()) {
            parent.addSubview(child)
        }
        views[15].setAccessibilityIdentifier("target")

        XCTAssertTrue(EditorFindResponderSupport.ownedView("target", under: views[0]) === views[15])
        XCTAssertEqual(views.map(\.lookups), Array(repeating: 1, count: 16))
    }

    private func makeDefaults() -> UserDefaults {
        let suiteName = "AppStateUpdate-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return defaults
    }
}

private final class LookupCountingView: NSView {
    var lookups = 0
    override func accessibilityIdentifier() -> String {
        lookups += 1
        return super.accessibilityIdentifier()
    }
}
