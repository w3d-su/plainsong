import AppKit
import MarkdownCore
@testable import Plainsong
import XCTest

/// Windows PR D2, W8 bullet 1: the lifecycle of an external event's scene. Failed and expired
/// opens, a second URL, launch, a closed owner window, claim tokens that tell owner scenes
/// apart, and a scene that already holds a New Window request.
@MainActor
final class WindowExternalEventSceneLifecycleAppTests: WindowExternalEventSceneTestCase {
    // MARK: - Failure and expiry

    func testAnOpenThatFailsInTheEventSceneClosesItAndReportsInTheFrontmostWindow() throws {
        attachLaunchScene()
        try primary.open(url: write("A.md", "alpha"), rememberAsLastOpened: false, preserveWorkspace: false)
        bringToFront(primary)
        let beta = try write("B.md", "beta")

        let event = deliver(beta)
        try FileManager.default.removeItem(at: beta)
        attach(event)

        XCTAssertFalse(KeyWindowRouter.shared.hasAttachedWindow(event.facade), "the blank window closed")
        XCTAssertFalse(primary.registry.connectedWindows.contains { $0 === event.facade.windowState })
        XCTAssertEqual(primary.presentedError?.title, "Could Not Open File")
        XCTAssertEqual(primary.shownSession.text, "alpha")
    }

    func testAnAdoptedOpenWhoseWindowAttachesAfterExpiryIsReportedAndItsWindowCloses() async throws {
        attachLaunchScene()
        try primary.open(url: write("A.md", "alpha"), rememberAsLastOpened: false, preserveWorkspace: false)
        bringToFront(primary)

        let event = try deliver(write("B.md", "beta"))
        WorkspaceWindowRequests.shared.expireAllForTesting()

        XCTAssertEqual(primary.presentedError?.title, "Could Not Open File")
        attach(event)
        try await waitUntilClosed(event.facade, "the late blank window closes")
        XCTAssertTrue(event.facade.isEmptyWorkspaceWindow, "the expired open does not run later")
    }

    /// An event scene whose open went elsewhere closes whenever it attaches: its mark has no
    /// deadline.
    func testAnUnusedEventSceneThatAttachesLateStillCloses() async throws {
        attachLaunchScene()
        bringToFront(primary)

        let event = try deliver(write("B.md", "beta"))
        WorkspaceWindowRequests.shared.expireAllForTesting()
        await settle()
        attach(event)

        try await waitUntilClosed(event.facade, "the unused event window closes")
        XCTAssertEqual(primary.shownSession.text, "beta")
        XCTAssertNil(primary.presentedError)
    }

    /// Two files from one Finder Open With: the event's scene takes the first, and the second
    /// asks for a window of its own.
    func testASecondURLForTheSameEventSceneAsksForOneMoreWindow() throws {
        attachLaunchScene()
        try primary.open(url: write("A.md", "alpha"), rememberAsLastOpened: false, preserveWorkspace: false)
        bringToFront(primary)
        attachesScenesImmediately = false

        let event = makeScene()
        try event.openExternalURL(write("B.md", "beta"))
        try event.openExternalURL(write("C.md", "gamma"))

        XCTAssertEqual(sceneRequests, 1)
        attach(event)
        XCTAssertEqual(event.facade.shownSession.text, "beta")
        let other = attachNextScene()
        XCTAssertEqual(other.shownSession.text, "gamma")
        XCTAssertFalse(attachedFacades.contains { $0.isEmptyWorkspaceWindow })
    }

    // MARK: - Launch and a closed owner window

    /// A cold launch whose URL reaches the launch scene before its window attaches.
    func testAColdLaunchEventOpensInTheLaunchWindow() async throws {
        try lastOpened.save(write("X.md", "xray"))
        let launch = makeScene()
        XCTAssertTrue(launch.facade === primary)

        try launch.openExternalURL(write("A.md", "alpha"))

        XCTAssertEqual(primary.shownSession.text, "alpha")
        attach(launch)
        await settle()
        XCTAssertTrue(KeyWindowRouter.shared.hasAttachedWindow(primary))
        primary.restoreLastOpenedFileIfNeeded()
        XCTAssertEqual(primary.shownSession.text, "alpha", "the opened file is not replaced by a restore")
        XCTAssertEqual(sceneRequests, 0)
    }

    /// Two files from one Finder Open With while Plainsong is not running: the first opens in
    /// the launch scene, and no scene has appeared yet to install `openWindow`.
    func testTheSecondFileOfAColdLaunchOpensBesideTheFirst() throws {
        let openScene = installNoOpenerYet()
        let launch = makeScene()

        try launch.openExternalURL(write("A.md", "alpha"), openScene: openScene)
        try launch.openExternalURL(write("B.md", "beta"), openScene: openScene)

        XCTAssertEqual(primary.shownSession.text, "alpha")
        attach(launch)
        XCTAssertEqual(attachNextScene().shownSession.text, "beta")
        XCTAssertEqual(primary.shownSession.text, "alpha")
    }

    /// The same with a scene of its own for the second file: that scene becomes its window.
    func testTheSecondFileOfAColdLaunchOpensInItsOwnEventScene() throws {
        let openScene = installNoOpenerYet()
        let launch = makeScene()
        let event = makeScene()

        try launch.openExternalURL(write("A.md", "alpha"), openScene: openScene)
        try event.openExternalURL(write("B.md", "beta"), openScene: openScene)
        attach(launch)
        attach(event)

        XCTAssertEqual(primary.shownSession.text, "alpha")
        XCTAssertEqual(event.facade.shownSession.text, "beta")
        XCTAssertEqual(pendingScenes, 0)
    }

    /// Forgets the opener the fixture installed, as before the first scene appears.
    private func installNoOpenerYet() -> () -> Void {
        WorkspaceSceneReopener.shared.resetForTesting()
        WorkspaceSceneReopener.shared.remember(primary)
        XCTAssertNil(WorkspaceSceneReopener.shared.sceneOpener)
        return { [weak self] in self?.pendingScenes += 1 }
    }

    func testLaunchRestoreDoesNotReplaceAFolderBeforeItsFirstDocumentLoads() throws {
        attachLaunchScene()
        let root = try makeRoot("blog", files: ["a.md": "alpha"])
        try primary.openWorkspace(url: root, rememberAsLastOpened: false)
        try lastOpened.save(write("previous.md", "previous"))
        XCTAssertNil(primary.shownSession.fileURL)

        primary.restoreLastOpenedFileIfNeeded()

        XCTAssertEqual(primary.workspaceRootURL, root)
        XCTAssertNil(primary.shownSession.fileURL)
    }

    /// A cold launch whose event gets a scene of its own beside the launch scene.
    func testAColdLaunchEventInItsOwnSceneOpensInTheLaunchWindow() async throws {
        let launch = makeScene()
        let event = try deliver(write("A.md", "alpha"))
        XCTAssertFalse(event.facade === primary)

        XCTAssertEqual(primary.shownSession.text, "alpha")
        attach(event)
        attach(launch)
        try await waitUntilClosed(event.facade, "the event window closes")
        XCTAssertTrue(KeyWindowRouter.shared.hasAttachedWindow(primary))
        XCTAssertEqual(sceneRequests, 0)
    }

    func testAnEventWithNoWindowOpenShowsInTheReclaimedOwner() async throws {
        attachLaunchScene()
        try closeOwnersWindow()

        let event = try deliver(write("A.md", "alpha"))

        XCTAssertTrue(event.facade === primary)
        XCTAssertNotNil(event.ownerClaimToken)
        XCTAssertEqual(primary.shownSession.text, "alpha")
        attach(event)
        await settle()
        XCTAssertEqual(attachedFacades.count, 1)
        XCTAssertTrue(KeyWindowRouter.shared.hasAttachedWindow(primary))
        XCTAssertEqual(sceneRequests, 0)
    }

    func testAnOwnerEventSceneBesideABusySiblingShowsTheFileInTheOwnersWindow() throws {
        attachLaunchScene()
        let sibling = try openNewWindow()
        try sibling.open(url: write("B.md", "beta"), rememberAsLastOpened: false, preserveWorkspace: false)
        try closeOwnersWindow()
        bringToFront(sibling)
        let requestsBefore = sceneRequests

        let event = try deliver(write("A.md", "alpha"))
        XCTAssertTrue(event.facade === primary)
        attach(event)

        XCTAssertEqual(primary.shownSession.text, "alpha")
        XCTAssertEqual(window(of: primary)?.isRestorable, true, "the app-owned window shows the file")
        XCTAssertEqual(sibling.shownSession.text, "beta")
        XCTAssertNil(sibling.presentedError)
        XCTAssertNil(primary.presentedError)
        XCTAssertEqual(sceneRequests, requestsBefore)
    }

    func testAnOwnerEventSceneBesideAnEmptySiblingClosesAndTheNextOwnerSceneStays() async throws {
        attachLaunchScene()
        let sibling = try openNewWindow()
        try closeOwnersWindow()
        bringToFront(sibling)

        let event = try deliver(write("A.md", "alpha"))
        XCTAssertTrue(event.facade === primary)
        XCTAssertEqual(sibling.shownSession.text, "alpha")
        attach(event)

        try await waitUntilClosed(primary, "the owner's event window closes")
        XCTAssertFalse(KeyWindowRouter.shared.isOwnerClaimed(primary))
        XCTAssertTrue(WindowOpenAdmission.admits(primary.windowState))
        // A Dock reopen.
        let reopened = makeScene()
        XCTAssertTrue(reopened.facade === primary)
        attach(reopened)
        await settle()
        XCTAssertTrue(KeyWindowRouter.shared.hasAttachedWindow(primary))
        XCTAssertTrue(primary.isEmptyWorkspaceWindow)
    }

    /// Owner scenes are told apart by their claim tokens. With façade-only keys, the first
    /// scene's mark would close the reopened window.
    func testAnUnusedOwnerEventSceneThatNeverAttachedCannotCloseALaterOwnerScene() async throws {
        attachLaunchScene()
        let sibling = try openNewWindow()
        try closeOwnersWindow()
        bringToFront(sibling)

        let event = try deliver(write("A.md", "alpha"))
        XCTAssertTrue(event.facade === primary)
        XCTAssertEqual(sibling.shownSession.text, "alpha")
        WorkspaceWindowRequests.shared.expireAllForTesting()
        XCTAssertFalse(KeyWindowRouter.shared.isOwnerClaimed(primary))
        let reopened = makeScene()
        XCTAssertTrue(reopened.facade === primary)
        XCTAssertNotEqual(reopened.ownerClaimToken, event.ownerClaimToken)
        attach(reopened)
        await settle()
        XCTAssertTrue(KeyWindowRouter.shared.hasAttachedWindow(primary))
        let reopenedWindow = window(of: primary)

        attach(event)
        await settle()

        XCTAssertTrue(KeyWindowRouter.shared.hasAttachedWindow(primary), "the stale scene closed as retired")
        XCTAssertTrue(window(of: primary) === reopenedWindow)
    }

    func testARetiredOwnerSceneThatReceivesAURLIsNotAdopted() async throws {
        attachLaunchScene()
        let sibling = try openNewWindow()
        try sibling.open(url: write("B.md", "beta"), rememberAsLastOpened: false, preserveWorkspace: false)
        try closeOwnersWindow()
        bringToFront(sibling)
        let retired = try deliver(write("expired.md", "expired"))
        WorkspaceWindowRequests.shared.expireAllForTesting()
        XCTAssertFalse(KeyWindowRouter.shared.isOwnerClaimed(primary))
        XCTAssertEqual(sibling.presentedError?.title, "Could Not Open File")
        sibling.dismissError()
        let current = makeScene()
        XCTAssertTrue(retired.facade === primary)
        XCTAssertTrue(current.facade === primary)
        let requestsBefore = sceneRequests

        try retired.openExternalURL(write("A.md", "alpha"))

        XCTAssertEqual(sceneRequests, requestsBefore + 1, "the open asked for a window of its own")
        let opened = try XCTUnwrap(scenes.last?.facade)
        XCTAssertEqual(opened.shownSession.text, "alpha")
        attach(retired)
        attach(current)
        await settle()
        XCTAssertTrue(KeyWindowRouter.shared.hasAttachedWindow(primary))
        XCTAssertTrue(primary.isEmptyWorkspaceWindow)
        WorkspaceWindowRequests.shared.expireAllForTesting()
        XCTAssertNil(sibling.presentedError, "no open is reported as lost")
    }

    // MARK: - A window that waits to show a file

    func testAnExternalOpenDoesNotTakeAWindowWaitingToShowAnotherFile() async throws {
        attachLaunchScene()
        try primary.open(url: write("X.md", "xray"), rememberAsLastOpened: false, preserveWorkspace: false)
        bringToFront(primary)

        let first = try deliver(write("A.md", "alpha"))
        try closeOwnersWindow()
        let second = try deliver(write("B.md", "beta"))
        attach(first)
        attach(second)
        await settle()

        XCTAssertEqual(first.facade.shownSession.text, "alpha")
        XCTAssertEqual(second.facade.shownSession.text, "beta")
        XCTAssertEqual(attachedFacades.count, 2)
    }

    func testANewFileDoesNotTakeAWindowWaitingToShowAnotherFile() throws {
        attachLaunchScene()
        try primary.open(url: write("X.md", "xray"), rememberAsLastOpened: false, preserveWorkspace: false)
        bringToFront(primary)
        attachesScenesImmediately = false
        let first = try deliver(write("A.md", "alpha"))

        first.facade.createNewFile(at: directory.appendingPathComponent("new.md"))
        XCTAssertEqual(sceneRequests, 1, "the new file asks for a window of its own")
        attach(first)

        XCTAssertEqual(first.facade.shownSession.text, "alpha")
        XCTAssertEqual(attachNextScene().shownSession.fileURL?.lastPathComponent, "new.md")
    }

    // MARK: - A scene that also holds a New Window request

    /// The scene keeps the New Window it took; the event asks for a window of its own.
    func testASceneHoldingANewWindowRequestKeepsItWhenAnEventReachesIt() async throws {
        attachLaunchScene()
        try primary.open(url: write("A.md", "alpha"), rememberAsLastOpened: false, preserveWorkspace: false)
        bringToFront(primary)
        attachesScenesImmediately = false
        XCTAssertTrue(WorkspaceWindowRequests.shared.openNewWindow(on: primary.registry))
        let newWindow = makePendingScene()

        try newWindow.openExternalURL(write("B.md", "beta"))

        XCTAssertEqual(sceneRequests, 2)
        attach(newWindow)
        await settle()
        XCTAssertTrue(KeyWindowRouter.shared.hasAttachedWindow(newWindow.facade))
        XCTAssertTrue(newWindow.facade.isEmptyWorkspaceWindow, "File › New Window stays empty")
        let opened = attachNextScene()
        XCTAssertEqual(opened.shownSession.text, "beta")
        XCTAssertFalse(attachedFacades.contains { $0.presentedError != nil })
    }

    /// A URL that reaches an attached window takes the frontmost-window path, as before.
    func testAURLThatReachesAnAttachedWindowFollowsTheFrontmostWindow() async throws {
        let launch = attachLaunchScene()
        try primary.open(url: write("A.md", "alpha"), rememberAsLastOpened: false, preserveWorkspace: false)
        _ = try openNewWindow()
        let siblingScene = try XCTUnwrap(scenes.last)
        bringToFront(siblingScene.facade)

        try siblingScene.openExternalURL(write("B.md", "beta"))

        XCTAssertEqual(siblingScene.facade.shownSession.text, "beta")
        XCTAssertEqual(sceneRequests, 1)
        bringToFront(primary)
        try launch.openExternalURL(write("C.md", "gamma"))
        XCTAssertEqual(sceneRequests, 2)
        XCTAssertEqual(scenes.last?.facade.shownSession.text, "gamma")
        await settle()
        XCTAssertEqual(attachedFacades.count, 3)
    }
}
