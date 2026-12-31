import AppKit
import MarkdownCore
@testable import Plainsong
import XCTest

/// Windows PR D2, W8 bullet 1 ("none is left blank"): a scene that took a request but whose
/// window attached only after the request expired (`WorkspaceWindowRequests`).
@MainActor
final class WindowLateSceneAppTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""
    private var directory: URL!
    private var primary: AppState!
    private var scenes: [WindowFacadeHolder] = []
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        KeyWindowRouter.shared.resetForTesting()
        suiteName = "WindowLateScene-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(suiteName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        primary = AppState(
            lastOpenedFileStore: MemoryLastOpenedFileStore(),
            recentItemStore: MemoryRecentItemStore(),
            workspaceSearchDebounceNanoseconds: 0,
            shouldRestoreLastOpenedFile: false,
            userDefaults: defaults
        )
        WorkspaceSceneReopener.shared.remember(primary)
        // The scene appears only when a test builds it, as a slow SwiftUI scene would.
        WorkspaceSceneReopener.shared.installOpenScene {}
        // The launch scene shows the owner.
        KeyWindowRouter.shared.attach(makeWindow(), to: makeScene().facade)
    }

    override func tearDown() async throws {
        for window in windows {
            window.orderOut(nil)
        }
        windows = []
        scenes = []
        primary = nil
        KeyWindowRouter.shared.resetForTesting()
        WindowOpenAdmission.resetForTesting()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    /// The open does not run late, so the window would stay blank: it closes.
    func testAWindowThatAttachesAfterItsOpenExpiredClosesInsteadOfStayingBlank() async throws {
        try primary.open(url: write("A.md", "alpha"), rememberAsLastOpened: false, preserveWorkspace: false)

        try primary.routeOpen(write("B.md", "beta"))
        let late = makeScene().facade
        WorkspaceWindowRequests.shared.expireAllForTesting()
        XCTAssertEqual(primary.presentedError?.title, "Could Not Open File")

        KeyWindowRouter.shared.attach(makeWindow(), to: late)

        try await waitUntil("the late blank window closes") {
            !KeyWindowRouter.shared.hasAttachedWindow(late)
        }
        XCTAssertTrue(late.isEmptyWorkspaceWindow, "the expired open does not run later")
        XCTAssertEqual(primary.shownSession.text, "alpha")
    }

    /// The scene appears only after its open expired, as in a slow launch, so it took no request.
    /// Only that one scene is late: the window of the next open stays.
    func testASceneThatAppearsAfterItsOpenExpiredClosesInsteadOfStayingBlank() async throws {
        try primary.open(url: write("A.md", "alpha"), rememberAsLastOpened: false, preserveWorkspace: false)

        try primary.routeOpen(write("B.md", "beta"))
        WorkspaceWindowRequests.shared.expireAllForTesting()
        XCTAssertEqual(primary.presentedError?.title, "Could Not Open File")
        let late = makeScene().facade
        KeyWindowRouter.shared.attach(makeWindow(), to: late)
        try await waitUntil("the late blank window closes") {
            !KeyWindowRouter.shared.hasAttachedWindow(late)
        }

        try primary.routeOpen(write("C.md", "gamma"))
        let next = makeScene().facade
        KeyWindowRouter.shared.attach(makeWindow(), to: next)
        await settle()
        XCTAssertTrue(KeyWindowRouter.shared.hasAttachedWindow(next))
        XCTAssertEqual(next.shownSession.text, "gamma")
    }

    /// A scene SwiftUI makes for a Finder open can take the late scene's place. It is that open's window.
    func testAnEventSceneAfterAnExpiredOpenKeepsItsFile() async throws {
        try primary.open(url: write("A.md", "alpha"), rememberAsLastOpened: false, preserveWorkspace: false)
        try primary.routeOpen(write("B.md", "beta"))
        WorkspaceWindowRequests.shared.expireAllForTesting()

        let event = makeScene()
        try event.openExternalURL(write("C.md", "gamma"))
        KeyWindowRouter.shared.attach(makeWindow(), to: event.facade)
        await settle()

        XCTAssertTrue(KeyWindowRouter.shared.hasAttachedWindow(event.facade))
        XCTAssertEqual(event.facade.shownSession.text, "gamma")
    }

    /// Something opened in the late window before it could close: it stays.
    func testALateWindowThatIsNoLongerEmptyStays() async throws {
        try primary.open(url: write("A.md", "alpha"), rememberAsLastOpened: false, preserveWorkspace: false)

        try primary.routeOpen(write("B.md", "beta"))
        let late = makeScene().facade
        WorkspaceWindowRequests.shared.expireAllForTesting()

        KeyWindowRouter.shared.attach(makeWindow(), to: late)
        try late.open(url: write("C.md", "gamma"), rememberAsLastOpened: false, preserveWorkspace: false)
        await settle()

        XCTAssertTrue(KeyWindowRouter.shared.hasAttachedWindow(late))
        XCTAssertEqual(late.shownSession.text, "gamma")
    }

    /// File › New Window asked for an empty window, so a late one stays.
    func testANewWindowThatAttachesAfterItsRequestExpiredStays() async {
        XCTAssertTrue(WorkspaceWindowRequests.shared.openNewWindow(on: primary.registry))
        let late = makeScene().facade
        WorkspaceWindowRequests.shared.expireAllForTesting()

        KeyWindowRouter.shared.attach(makeWindow(), to: late)
        await settle()

        XCTAssertTrue(KeyWindowRouter.shared.hasAttachedWindow(late))
    }

    /// Every scene that claims the owner shares its façade. An open that expired in one owner
    /// scene must not close the next owner scene (a Dock reopen) once the first claim is gone.
    func testAnExpiredOpenOnTheOwnerDoesNotCloseALaterOwnerScene() async throws {
        let sibling = makeScene()
        KeyWindowRouter.shared.attach(makeWindow(), to: sibling.facade)
        try sibling.facade.open(url: write("A.md", "alpha"), rememberAsLastOpened: false, preserveWorkspace: false)
        let ownerWindow = try XCTUnwrap(windows.first)
        ownerWindow.orderFront(nil)
        ownerWindow.performClose(nil)
        XCTAssertFalse(KeyWindowRouter.shared.hasAttachedWindow(primary))

        try sibling.facade.routeOpen(write("B.md", "beta"))
        let first = makeScene()
        XCTAssertTrue(first.facade === primary, "the request went to a scene of the app-owned façade")
        WorkspaceWindowRequests.shared.expireAllForTesting()
        XCTAssertEqual(sibling.facade.presentedError?.title, "Could Not Open File")
        XCTAssertFalse(KeyWindowRouter.shared.isOwnerClaimed(primary))

        let reopened = makeScene()
        XCTAssertTrue(reopened.facade === primary)
        KeyWindowRouter.shared.attach(makeWindow(), to: primary, ownerClaimToken: reopened.ownerClaimToken)
        await settle()

        XCTAssertTrue(KeyWindowRouter.shared.hasAttachedWindow(primary), "the reopened window stays")
        XCTAssertTrue(primary.isEmptyWorkspaceWindow, "the expired open never runs there")
    }

    func testDeferredBlankCloseDoesNotCloseAReclaimedOwnerAfterAttach() async throws {
        let router = KeyWindowRouter.shared
        let old = try XCTUnwrap(windows.first)
        old.close()
        let unused = makeScene()
        XCTAssertTrue(unused.facade === primary)
        let token = try XCTUnwrap(unused.ownerClaimToken)
        WorkspaceWindowRequests.shared.closeWhenAttached(ExternalEventScene(facade: primary, ownerClaimToken: token))
        let unusedWindow = makeWindow()
        router.attach(unusedWindow, to: primary, ownerClaimToken: token)
        // Reclaim synchronously before the deferred MainActor task can run.
        unusedWindow.close()
        let replacement = makeScene()
        let replacementWindow = makeWindow()
        XCTAssertTrue(replacement.facade === primary)
        router.attach(replacementWindow, to: primary, ownerClaimToken: replacement.ownerClaimToken)
        await settle()

        XCTAssertTrue(router.facade(for: replacementWindow) === primary)
        XCTAssertTrue(primary.isEmptyWorkspaceWindow)
    }

    func testReclaimedOwnerFallsBackWhenWYSIWYGWasDisabledWhileClosed() throws {
        let router = KeyWindowRouter.shared
        primary.preferences.setExperimentalWYSIWYGEnabled(true)
        primary.setLayoutMode(.wysiwyg)
        let sibling = makeScene().facade
        router.attach(makeWindow(), to: sibling)
        sibling.setLayoutMode(.sourcePreview)
        try XCTUnwrap(windows.first).close()
        XCTAssertFalse(router.hasAttachedWindow(primary))
        sibling.preferences.setExperimentalWYSIWYGEnabled(false)

        let reopened = makeScene()
        XCTAssertTrue(reopened.facade === primary)
        router.attach(makeWindow(), to: primary, ownerClaimToken: reopened.ownerClaimToken)

        XCTAssertEqual(primary.layoutMode, .sourceOnly)
        XCTAssertNotNil(primary.wysiwygFallbackMessage)
        XCTAssertEqual(sibling.layoutMode, .sourcePreview)
        sibling.preferences.setExperimentalWYSIWYGEnabled(true)
        XCTAssertEqual(primary.layoutMode, .sourceOnly)
        XCTAssertFalse(primary.shouldUseWYSIWYGPresentation)
    }

    // MARK: - Fixture

    private func makeScene() -> WindowFacadeHolder {
        let scene = WindowFacadeHolder(owner: primary)
        scenes.append(scene)
        return scene
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        windows.append(window)
        return window
    }

    private func write(_ name: String, _ text: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// Lets the deferred close decision run.
    private func settle() async {
        for _ in 0 ..< 10 {
            await Task.yield()
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    private func waitUntil(_ description: String, condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for \(description)")
        throw CocoaError(.userCancelled)
    }
}
