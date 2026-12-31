import AppKit
import Combine
import Foundation
@testable import MarkdownCore
@testable import Plainsong
import SwiftUI
import WorkspaceKit
import XCTest

/// The folder is read again after every save. Only the views that show the tree may update for it
/// (`docs/decisions/2026-12-24-publish-the-file-tree-on-its-own.md`).
@MainActor
final class WorkspaceTreeUpdateScopeAppTests: SharedRootAppTestCase {
    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        for window in windows {
            window.contentView = nil
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()
        try await super.tearDown()
    }

    // MARK: - Publishes

    /// Both windows show the folder, so both read it again after either one saves.
    func testReadingTheFolderAfterASavePublishesOnlyTheTreeInEveryWindow() async throws {
        let root = try makeRoot("root")
        try await openPair(root: root)
        try await settle()
        let savedRow = try XCTUnwrap(node("a.md", in: primary)?.id)
        primary.replaceDocumentText("alpha text, edited")
        try primary.save(session: primary.shownSession)
        try await settle()

        primary.refreshWorkspaceAfterFileSystemChange()
        // Starting a read also resets the workspace search, which is not counted here.
        let trees = [primary, second].map { PublishCount($0!.windowState.workspaceTreeStore.objectWillChange) }
        let publishes = [primary, second].map { PublishCount($0!.objectWillChange) }
        await primary.workspaceReloadTask?.value
        try await settle()

        XCTAssertEqual(publishes.map(\.count), [0, 0])
        XCTAssertEqual(trees.map(\.count), [1, 1])
        // A save replaces the file, so the tree really did change: its row has a new ID.
        XCTAssertNotEqual(node("a.md", in: primary)?.id, savedRow)
        XCTAssertEqual(primary.workspaceTree?.selectedNode?.name, "a.md")
        XCTAssertEqual(node("a.md", in: second)?.id, node("a.md", in: primary)?.id)
    }

    /// The editor's image inserter works for one file only. The folder read that follows a save
    /// can be what makes it work again, and no longer updates the editor by itself.
    func testReplacingTheImageAuthorityPublishesTheSession() async throws {
        let root = try makeRoot("root")
        try await open(primary, root: root)
        try await settle()
        let session: DocumentSession = primary.shownSession
        let identity = ObjectIdentifier(session)
        let replaced = try XCTUnwrap(primary.editorImageAssetDocumentAuthorities[identity])
        let publishes = PublishCount(session.objectWillChange)

        try primary.save(session: session)
        XCTAssertNotNil(primary.editorImageAssetInserter)
        XCTAssertGreaterThan(publishes.count, 0, "saving an unchanged document")

        // As if the file could not be opened again right after it was written.
        primary.editorImageAssetDocumentAuthorities[identity] = replaced
        XCTAssertNil(primary.editorImageAssetInserter)
        let beforeReading = publishes.count
        primary.scheduleWorkspaceReload(root: root, selectFirstIfNeeded: false, errorTitle: "Reload")
        await primary.workspaceReloadTask?.value
        XCTAssertNotNil(primary.editorImageAssetInserter)
        XCTAssertEqual(publishes.count, beforeReading + 1, "the folder read that restores it")

        primary.scheduleWorkspaceReload(root: root, selectFirstIfNeeded: false, errorTitle: "Reload")
        await primary.workspaceReloadTask?.value
        XCTAssertEqual(publishes.count, beforeReading + 1, "a folder read that finds nothing new")
    }

    /// The reverse: another program replaced the file's folder, so the inserter stops working.
    /// The editor has to hear of that as well, or it takes an image and drops it.
    func testLosingTheImageAuthorityPublishesTheWindow() async throws {
        let root = try makeRoot("root", files: ["posts/a.md": "alpha text"])
        try await open(primary, root: root)
        try await settle()
        XCTAssertNotNil(primary.editorImageAssetInserter)
        let posts = root.appendingPathComponent("posts", isDirectory: true)
        // Outside the folder: a new Markdown path would publish the completions.
        try FileManager.default.moveItem(at: posts, to: directory.appendingPathComponent("old", isDirectory: true))
        try FileManager.default.createDirectory(at: posts, withIntermediateDirectories: false)
        try Data("alpha text".utf8).write(to: posts.appendingPathComponent("a.md"))

        primary.scheduleWorkspaceReload(root: root, selectFirstIfNeeded: false, errorTitle: "Reload")
        let publishes = PublishCount(primary.objectWillChange)
        await primary.workspaceReloadTask?.value

        XCTAssertNil(primary.editorImageAssetInserter)
        XCTAssertGreaterThan(publishes.count, 0)
    }

    // MARK: - Views

    /// No window update announces the new file or the new selection.
    func testTheFilesSidebarFollowsTheTreeAlone() async throws {
        let root = try makeRoot("root")
        primary.showAllFiles = true
        try await open(primary, root: root)
        let window = host(WorkspaceFilesSidebar().environmentObject(primary))
        var found: NSTableView?
        try await waitUntil("the rows show") {
            found = self.firstTable(in: window.contentView)
            return found?.numberOfRows == 3 // The folder, a.md and b.md.
        }
        let table = try XCTUnwrap(found)
        try await waitUntil("a.md is selected") { table.selectedRow == 1 }
        try await settle()

        let selecting = PublishCount(primary.objectWillChange)
        let other = try XCTUnwrap(node("b.md", in: primary)?.id)
        primary.workspaceTree?.selectNode(id: other)
        try await waitUntil("the selection moves") { table.selectedRow == 2 }
        XCTAssertEqual(selecting.count, 0)

        // Not a Markdown file or an image: those also change the completions, which publish.
        try Data("new".utf8).write(to: root.appendingPathComponent("aa.txt"))
        primary.scheduleWorkspaceReload(root: root, selectFirstIfNeeded: false, errorTitle: "Reload")
        let reading = PublishCount(primary.objectWillChange)
        await primary.workspaceReloadTask?.value
        try await waitUntil("the new file shows") { table.numberOfRows == 4 }
        try await waitUntil("the shown document is selected again") { table.selectedRow == 1 }
        XCTAssertEqual(reading.count, 0)
    }

    /// Search is not ready while the folder is being read. If the sidebar updates for another
    /// reason in that time, it has to notice when the read ends.
    func testTheSearchSidebarIsReadyAgainAfterTheFolderIsRead() async throws {
        let root = try makeRoot("root")
        try await open(primary, root: root)
        let window = host(WorkspaceSearchSidebar().environmentObject(primary))
        let ready = "Type to search Markdown and MDX files."
        try await waitUntil("the sidebar is ready") { self.shows(ready, in: window) }

        await scanner.gate.holdNext()
        primary.scheduleWorkspaceReload(root: root, selectFirstIfNeeded: false, errorTitle: "Reload")
        primary.objectWillChange.send()
        try await waitUntil("the sidebar waits for the folder") { self.shows("Preparing workspace…", in: window) }
        try await settle(waitingForReload: false)

        let publishes = PublishCount(primary.objectWillChange)
        await scanner.gate.release()
        try await waitUntil("the sidebar is ready again") { self.shows(ready, in: window) }
        XCTAssertEqual(publishes.count, 0)
    }
}

// MARK: - Helpers

@MainActor
private extension WorkspaceTreeUpdateScopeAppTests {
    /// Lets the work that follows an open, an edit or a save finish, so only later changes count.
    func settle(waitingForReload: Bool = true) async throws {
        if waitingForReload {
            await primary.workspaceReloadTask?.value
        }
        for facade in [primary!, second!] {
            facade.cancelAutosave(for: facade.shownSession)
            await facade.shownSession.statisticsTask?.value
            await facade.completionWorkspaceTask?.value
        }
        // A hosted view's own first updates.
        try await Task.sleep(nanoseconds: 500_000_000)
    }

    func host(_ view: some View) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 280, height: 360),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = "WorkspaceTreeUpdateScope-\(UUID().uuidString)"
        window.contentView = NSHostingView(rootView: view.frame(width: 280, height: 360))
        window.orderFront(nil)
        windows.append(window)
        return window
    }

    func firstTable(in view: NSView?) -> NSTableView? {
        guard let view else { return nil }
        return view as? NSTableView ?? view.subviews.lazy.compactMap { self.firstTable(in: $0) }.first
    }

    func shows(_ status: String, in window: NSWindow) -> Bool {
        let identifier = WorkspaceSearchAccessibility.status
        // The system puts the text in the label or in the value.
        return AccessibilityQuery.find(identifier: identifier, label: status, in: window) != nil
            || AccessibilityQuery.find(identifier: identifier, label: nil, in: window)
            .flatMap(AccessibilityQuery.value(of:)) == status
    }
}

@MainActor
private final class PublishCount {
    private(set) var count = 0
    private var subscription: AnyCancellable?

    init(_ publisher: ObservableObjectPublisher) {
        subscription = publisher.sink { [weak self] in self?.count += 1 }
    }
}
