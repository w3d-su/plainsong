import AppKit
import Combine
@testable import EditorKit
import Foundation
@testable import MarkdownCore
@testable import Plainsong
import SwiftUI
import WorkspaceKit
import XCTest

/// Which changes re-evaluate the whole window, and which reach only the views that show them
/// (`docs/decisions/2026-12-23-publish-typing-changes-only-where-they-show.md`).
@MainActor
final class WindowUpdateScopeAppTests: XCTestCase {
    private var directory: URL!
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WindowUpdateScope-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        KeyWindowRouter.shared.resetForTesting()
        for window in windows {
            window.contentView = nil
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Workspace search

    func testSearchResultsPublishTheSearchStoreAndNotTheWindow() async throws {
        let provider = ActiveSearchRefreshProvider()
        let fixture = try makeActiveSearchRefreshFixture(
            provider: provider,
            scanner: ActiveSearchRefreshScanner(),
            files: ["a.md": "alpha needle"],
            currentPath: "a.md"
        )
        defer { cleanUpActiveSearchRefreshFixture(fixture) }
        let appState = fixture.appState
        appState.setWorkspaceSearchQuery(TextSearchQuery(pattern: "needle"))
        try await waitForActiveSearchRefresh("search starts") { provider.requests.count == 1 }
        let context = activeSearchRefreshContext(provider.requests[0])
        let result = activeSearchRefreshResult(path: "a.md", text: "alpha needle", needle: "needle")

        let window = PublishCounter(appState.objectWillChange)
        let store = PublishCounter(appState.windowState.workspaceSearchStore.objectWillChange)
        provider.yield(.fileResult(context, result), to: 0)
        provider.yield(
            .progress(context, WorkspaceSearchProgress(completedFileCount: 1, candidateFileCount: 1)),
            to: 0
        )
        try await waitForActiveSearchRefresh("results apply") {
            appState.workspaceSearchState.progress?.completedFileCount == 1
        }

        XCTAssertEqual(appState.workspaceSearchState.fileResults, [result])
        XCTAssertEqual(store.count, 2)
        XCTAssertEqual(window.count, 0)
    }

    /// A query left open in the sidebar restarts after an edit.
    func testAnEditThatRestartsAnOpenSearchDoesNotPublishTheWindow() async throws {
        let provider = ActiveSearchRefreshProvider()
        let fixture = try makeActiveSearchRefreshFixture(
            provider: provider,
            scanner: ActiveSearchRefreshScanner(),
            files: ["a.md": "alpha needle"],
            currentPath: "a.md"
        )
        defer { cleanUpActiveSearchRefreshFixture(fixture) }
        let appState = fixture.appState
        // The first completion refresh publishes; let it finish so only the edit is counted.
        appState.scheduleCompletionWorkspaceRefresh()
        await appState.completionWorkspaceTask?.value
        appState.setWorkspaceSearchQuery(TextSearchQuery(pattern: "needle"))
        try await waitForActiveSearchRefresh("search starts") { provider.requests.count == 1 }

        let window = PublishCounter(appState.objectWillChange)
        let store = PublishCounter(appState.windowState.workspaceSearchStore.objectWillChange)
        appState.applyAuthorizedEditorText("beta needle", to: appState.shownSession)
        try await waitForActiveSearchRefresh("search restarts") { provider.requests.count == 2 }

        XCTAssertEqual(store.count, 0, "edit-driven refresh stages until a terminal event")
        XCTAssertEqual(window.count, 0)
    }

    /// No window update announces a result, so the sidebar has to follow the store itself.
    func testTheSearchSidebarFollowsTheStoreAlone() async throws {
        let provider = ActiveSearchRefreshProvider()
        let fixture = try makeActiveSearchRefreshFixture(
            provider: provider,
            scanner: ActiveSearchRefreshScanner(),
            files: ["a.md": "alpha needle"],
            currentPath: "a.md"
        )
        defer { cleanUpActiveSearchRefreshFixture(fixture) }
        let appState = fixture.appState
        appState.updateWorkspaceSearchQueryText("needle")
        try await waitForActiveSearchRefresh("search starts") { provider.requests.count == 1 }
        let sidebar = host(WorkspaceSearchSidebar().environmentObject(appState), width: 280, height: 360)
        let shown: @MainActor () -> String = { AccessibilityQuery.summary(in: sidebar) }
        try await waitUntil("the sidebar shows", shown: shown) {
            WorkspaceSearchFieldFocus.findSearchTextField(in: sidebar.contentView) != nil
        }
        let row = WorkspaceSearchAccessibility.rowLabel(relativePath: "a.md", lineNumber: 1, snippet: "alpha needle")
        XCTAssertNil(AccessibilityQuery.find(identifier: nil, label: row, in: sidebar))
        // The sidebar refreshes itself while it settles in its window. A result that arrives then
        // shows even if the sidebar does not observe the store.
        try await Task.sleep(nanoseconds: 500_000_000)

        let window = PublishCounter(appState.objectWillChange)
        let result = activeSearchRefreshResult(path: "a.md", text: "alpha needle", needle: "needle")
        provider.yield(.fileResult(activeSearchRefreshContext(provider.requests[0]), result), to: 0)
        try await waitUntil("the result shows", shown: shown) {
            AccessibilityQuery.find(identifier: nil, label: row, in: sidebar) != nil
        }
        XCTAssertEqual(window.count, 0)
    }

    // MARK: - Shown document

    func testDirtyStateWordCountsAndSavesPublishTheSessionAndNotTheWindow() throws {
        let document = try makeDocument(text: "alpha\n")
        let session = document.session
        let window = PublishCounter(document.appState.objectWillChange)
        let published = PublishCounter(session.objectWillChange)

        document.appState.applyAuthorizedEditorText("alpha beta\n", to: session)
        XCTAssertTrue(session.isDirty)
        XCTAssertEqual(published.count, 1, "the dirty state")
        session.refreshStatistics()
        XCTAssertEqual(session.availableStatistics?.wordCount, 2)
        XCTAssertEqual(published.count, 2, "the word count")
        try document.appState.save(session: session)
        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(published.count, 3, "the save")
        // Every save replaces the file, and the editor's image inserter works for one file only.
        try document.appState.save(session: session)
        XCTAssertEqual(published.count, 4, "saving an unchanged document")

        XCTAssertEqual(window.count, 0)
    }

    /// The editor does not hold an edit made elsewhere, such as in the Inspector, until the session
    /// publishes. It already shows its own typing.
    func testOnlyEditsFromOutsideTheEditorPublishTheSessionAfterAPause() async throws {
        let document = try makeDocument(text: "day 1\n")
        let session = document.session
        // The first completion refresh publishes the window; let it finish.
        document.appState.scheduleCompletionWorkspaceRefresh()
        await document.appState.completionWorkspaceTask?.value
        // Every text here has the same counts, so after the first, none of them publishes by itself.
        func edit(_ day: Int, _ apply: (String, DocumentSession) -> Void) {
            apply("day \(day)\n", session)
            document.appState.cancelAutosave(for: session)
        }
        let window = PublishCounter(document.appState.objectWillChange)
        let published = PublishCounter(session.objectWillChange)

        edit(2, document.appState.replaceDocumentText)
        XCTAssertEqual(published.count, 1, "the dirty state")
        try await waitUntil("the first pause publishes") { published.count == 2 }
        for day in 3 ... 5 {
            edit(day, document.appState.replaceDocumentText)
        }
        XCTAssertEqual(published.count, 2, "typing in an Inspector field must not reload the editor on every key")
        try await waitUntil("the second pause publishes") { published.count == 3 }
        edit(6, document.appState.applyAuthorizedEditorText)
        let count = try XCTUnwrap(session.statisticsTask)
        await count.value
        XCTAssertEqual(published.count, 3, "typing in the editor")

        XCTAssertEqual(window.count, 0)
    }

    /// The title, the jump bar and the `hasOpenDocument` checks read these through `AppState`.
    func testARenamePublishesTheWindowBeforeTheChange() throws {
        let document = try makeDocument(text: "alpha\n")
        var namesSeenAtPublish: [String?] = []
        let probe = document.appState.objectWillChange.sink { _ in
            namesSeenAtPublish.append(document.appState.shownSession.fileURL?.lastPathComponent)
        }
        defer { probe.cancel() }

        document.session.relocate(to: directory.appendingPathComponent("renamed.md"))
        XCTAssertEqual(namesSeenAtPublish, ["post.md"])

        document.session.relocate(to: directory.appendingPathComponent("renamed.mdx"))
        XCTAssertEqual(document.appState.shownSession.fileKind, .mdx)
        XCTAssertEqual(namesSeenAtPublish, ["post.md", "renamed.md", "renamed.mdx"], "the URL, then the kind")
    }

    func testSwitchingDocumentsMovesTheObservation() {
        let first = DocumentSession(text: "first", url: directory.appendingPathComponent("first.md"))
        let second = DocumentSession(text: "second", url: directory.appendingPathComponent("second.md"))
        let appState = AppState(shownSession: first, shouldRestoreLastOpenedFile: false)
        appState.setCurrentDocument(second)
        let window = PublishCounter(appState.objectWillChange)

        first.relocate(to: directory.appendingPathComponent("first-renamed.md"))
        XCTAssertEqual(window.count, 0)
        second.relocate(to: directory.appendingPathComponent("second-renamed.md"))
        XCTAssertEqual(window.count, 1)
    }

    /// Neither view has an `AppState` here: each follows the session itself.
    func testTheStatusBarAndTheEditedDotFollowTheSessionAlone() async throws {
        let session = DocumentSession(text: "one", fileKind: .markdown)
        let window = host(
            WorkspaceStatusBar(session: session)
                .accessibilityIdentifier("status")
                .background(WindowMetadataAccessor(session: session))
        )
        let shown: @MainActor () -> String = { AccessibilityQuery.summary(in: window) }
        try await waitUntil("the first count shows", shown: shown) {
            self.statusText(in: window).contains("1 words")
        }
        XCTAssertFalse(window.isDocumentEdited)

        session.replaceText("one two three")
        try await waitUntil("the edit shows", shown: shown) {
            window.isDocumentEdited && self.statusText(in: window).contains("3 words")
        }

        let url = directory.appendingPathComponent("saved.md")
        session.markSaved(text: session.text, url: url)
        try await waitUntil("the save clears the dot") {
            !window.isDocumentEdited && window.representedURL == url
        }
    }

    // MARK: - Save menu

    /// Save is off while the editor holds a composition, so typing Zhuyin toggles it every phrase.
    func testACompositionPublishesOnlyTheSaveItems() async throws {
        let document = try makeDocument(text: "alpha\n")
        // Export depends on the real key window, which may change while this test counts.
        document.appState.exportHTMLOperations.panelWindowProvider = { nil }
        let menu = MenuBarState(appState: document.appState)
        XCTAssertEqual(menu.saveMenu.snapshot, SaveMenuSnapshot(appState: document.appState))
        XCTAssertTrue(menu.saveMenu.snapshot.canSave)
        let menuBar = PublishCounter(menu.$snapshot.dropFirst().map { _ in () })
        let saveItems = PublishCounter(menu.saveMenu.$snapshot.dropFirst().map { _ in () })
        let composition = try makeComposition(in: document)

        composition.begin()
        try await waitUntil("Save turns off") { !menu.saveMenu.snapshot.canSave }
        XCTAssertFalse(menu.saveMenu.snapshot.canSaveAs)
        composition.end()
        try await waitUntil("Save turns back on") { menu.saveMenu.snapshot.canSave }

        XCTAssertEqual(saveItems.count, 2)
        XCTAssertEqual(menuBar.count, 0)
    }

    /// The running app's File menu: Save follows a composition through `SaveMenuItems`.
    func testTheFileMenuFollowsAComposition() async throws {
        let document = try makeDocument(text: "alpha\n")
        KeyWindowRouter.shared.testingPin = document.appState
        KeyWindowRouter.shared.objectWillChange.send()
        try await waitUntil("Save is on") { self.fileMenuItem("Save")?.isEnabled == true }
        let composition = try makeComposition(in: document)

        composition.begin()
        try await waitUntil("Save turns off") {
            self.fileMenuItem("Save")?.isEnabled == false && self.fileMenuItem("Save As…")?.isEnabled == false
        }
        composition.end()
        try await waitUntil("Save turns back on") {
            self.fileMenuItem("Save")?.isEnabled == true && self.fileMenuItem("Save As…")?.isEnabled == true
        }
    }

    /// The shortcut keeps its action and its target through the same composition.
    func testTheSaveShortcutStillSavesAfterAComposition() async throws {
        let document = try makeDocument(text: "alpha\n")
        KeyWindowRouter.shared.testingPin = document.appState
        KeyWindowRouter.shared.objectWillChange.send()
        try await waitUntil("Save is on") { self.fileMenuItem("Save")?.isEnabled == true }
        let composition = try makeComposition(in: document)
        composition.begin()
        try await waitUntil("Save turns off") { self.fileMenuItem("Save")?.isEnabled == false }
        document.appState.applyAuthorizedEditorText("alpha beta\n", to: document.session)
        composition.end()
        document.appState.cancelAutosave(for: document.session)
        try await waitUntil("Save turns back on") { self.fileMenuItem("Save")?.isEnabled == true }
        XCTAssertTrue(document.session.isDirty)

        let commandS = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
            characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1
        ))
        XCTAssertEqual(NSApp.mainMenu?.performKeyEquivalent(with: commandS), true)

        XCTAssertNil(document.appState.presentedError)
        XCTAssertFalse(document.session.isDirty)
        let saved = try String(contentsOf: directory.appendingPathComponent("post.md"), encoding: .utf8)
        XCTAssertEqual(saved, "alpha beta\n")
    }
}

// MARK: - Helpers

@MainActor
private extension WindowUpdateScopeAppTests {
    struct Document {
        let appState: AppState
        let session: DocumentSession
    }

    struct Composition {
        let begin: () -> Void
        let end: () -> Void
    }

    /// One saved file open in a window, without a folder.
    func makeDocument(text: String) throws -> Document {
        let url = directory.appendingPathComponent("post.md")
        try text.write(to: url, atomically: true, encoding: .utf8)
        let session = DocumentSession(text: text, url: url, fileKind: .markdown)
        return Document(appState: AppState(shownSession: session, shouldRestoreLastOpenedFile: false), session: session)
    }

    /// The events the editor sends App when marked text starts and when it is committed.
    func makeComposition(in document: Document) throws -> Composition {
        let binding = document.appState.editorDocumentBinding(for: document.session)
        let installation = EditorDocumentBindingInstallation(
            bindingID: binding.id,
            installationID: EditorDocumentBindingInstallationID()
        )
        binding.onLifecycle(.installed(installation))
        let source = binding.sourceContract.snapshot()
        XCTAssertEqual(binding.sourceContract.writer(.activate(installation, from: source)), .activated(source))
        return Composition(
            begin: { binding.sourceContract.pendingSource(.began(installation)) },
            end: { binding.sourceContract.pendingSource(.synchronized(installation)) }
        )
    }

    func host(_ view: some View, width: CGFloat = 480, height: CGFloat = 60) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: width, height: height),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = "WindowUpdateScope-\(UUID().uuidString)"
        window.contentView = NSHostingView(rootView: view.frame(width: width, height: height))
        window.orderFront(nil)
        windows.append(window)
        return window
    }

    func statusText(in window: NSWindow) -> String {
        AccessibilityQuery.find(identifier: "status", label: nil, in: window)
            .flatMap(AccessibilityQuery.text(of:)) ?? ""
    }

    /// SwiftUI fills a menu when it is about to open, so ask it to before reading an item.
    func fileMenuItem(_ title: String) -> NSMenuItem? {
        guard let menu = NSApp.mainMenu?.items.first(where: { $0.title == "File" })?.submenu else { return nil }
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        return menu.items.first { $0.title == title }
    }

    func waitUntil(
        _ description: String,
        shown: @MainActor () -> String = { "" },
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for \(description). \(shown())")
    }
}

@MainActor
private final class PublishCounter {
    private(set) var count = 0
    private var subscription: AnyCancellable?

    init(_ publisher: some Publisher<Void, Never>) {
        subscription = publisher.sink { [weak self] in self?.count += 1 }
    }
}
