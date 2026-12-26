import AppKit
import MarkdownCore
@testable import Plainsong
import XCTest

/// Windows PR D2, W8 bullet 1: a Finder, Dock, or `open -a` event arrives in a scene SwiftUI
/// makes for it, before that scene's window attaches. The scene is WD7's new window, or it
/// closes as it attaches when another window takes the open, so exactly one window acts and
/// none is left blank. The rows match the 2026-12-05 owner smoke and trace (S1–S5).
@MainActor
final class WindowExternalEventSceneAppTests: WindowExternalEventSceneTestCase {
    /// Smoke row 1, trace S1.
    func testAnEmptyFrontmostWindowTakesTheEventAndTheEventSceneCloses() async throws {
        attachLaunchScene()
        bringToFront(primary)

        let event = try deliver(write("E.md", "echo"))

        XCTAssertEqual(primary.shownSession.text, "echo")
        XCTAssertTrue(event.facade.isEmptyWorkspaceWindow)
        XCTAssertEqual(sceneRequests, 0)
        attach(event)
        try await waitUntilClosed(event.facade, "the unused event window closes")
        XCTAssertFalse(primary.registry.connectedWindows.contains { $0 === event.facade.windowState })
        XCTAssertFalse(WindowOpenAdmission.admits(event.facade.windowState))
        XCTAssertTrue(KeyWindowRouter.shared.hasAttachedWindow(primary))
        XCTAssertEqual(primary.shownSession.text, "echo")
        XCTAssertNil(primary.presentedError)
    }

    /// Smoke row 2, trace S2: the event's own scene is the new window, so no other scene is
    /// requested.
    func testABusyFrontmostWindowOpensTheEventInItsOwnScene() async throws {
        attachLaunchScene()
        try primary.open(url: write("A.md", "alpha"), rememberAsLastOpened: false, preserveWorkspace: false)
        bringToFront(primary)

        let event = try deliver(write("F.md", "foxtrot"))

        XCTAssertEqual(primary.shownSession.text, "alpha")
        XCTAssertTrue(event.facade.isEmptyWorkspaceWindow)
        attach(event)
        XCTAssertEqual(event.facade.shownSession.text, "foxtrot")
        await settle()
        XCTAssertTrue(KeyWindowRouter.shared.hasAttachedWindow(event.facade))

        // Session-only publication changes must not replay the event-scene claim or replace
        // the hosting window when WindowMetadataAccessor reports it again.
        let attachedWindow = try XCTUnwrap(window(of: event.facade))
        let session = event.facade.shownSession
        event.facade.applyAuthorizedEditorText("foxtrot edited", to: session)
        session.refreshStatistics()
        KeyWindowRouter.shared.attach(
            attachedWindow,
            to: event.facade,
            ownerClaimToken: event.ownerClaimToken
        )
        XCTAssertTrue(KeyWindowRouter.shared.hasAttachedWindow(event.facade))
        XCTAssertEqual(event.facade.shownSession.text, "foxtrot edited")
        XCTAssertEqual(session.availableStatistics?.wordCount, 2)
        XCTAssertEqual(primary.shownSession.text, "alpha")
        XCTAssertNil(primary.presentedError)
        XCTAssertNil(event.facade.presentedError)
        XCTAssertEqual(sceneRequests, 0, "no second scene was requested")
    }

    /// Smoke row 3, trace S3 (WD1).
    func testAFileAnotherWindowShowsComesForwardAndTheEventSceneCloses() async throws {
        attachLaunchScene()
        let echo = try write("E.md", "echo")
        try primary.open(url: echo, rememberAsLastOpened: false, preserveWorkspace: false)
        let checklist = try openNewWindow()
        try checklist.open(url: write("checklist.md", "list"), rememberAsLastOpened: false, preserveWorkspace: false)
        bringToFront(checklist)
        KeyWindowRouter.shared.testingAppIsActive = false

        let event = deliver(echo)

        XCTAssertTrue(KeyWindowRouter.shared.focusedWindowState === primary.windowState)
        XCTAssertTrue(PendingWindowFocus.shared.pendingWindow === window(of: primary))
        XCTAssertEqual(checklist.shownSession.text, "list")
        XCTAssertNil(checklist.presentedError)
        XCTAssertEqual(sceneRequests, 1, "only the New Window above asked for a scene")
        attach(event)
        try await waitUntilClosed(event.facade, "the unused event window closes")
    }

    func testOpeningAShownMissingFileFocusesItsWindow() throws {
        attachLaunchScene()
        let file = try write("gone.md", "original")
        try primary.open(url: file, rememberAsLastOpened: false, preserveWorkspace: false)
        try FileManager.default.removeItem(at: file)
        let other = try openNewWindow()

        other.routeOpen(file)

        XCTAssertTrue(KeyWindowRouter.shared.focusedWindowState === primary.windowState)
        XCTAssertNil(other.presentedError)
        XCTAssertTrue(other.isEmptyWorkspaceWindow)
    }

    func testStandaloneActivationChecksTheIdentityOfTheRead() throws {
        attachLaunchScene()
        let file = try write("original.md", "original")
        let link = directory.appendingPathComponent("alias.md")
        try FileManager.default.linkItem(at: file, to: link)
        try primary.activateFileSession(url: file)
        let other = try openNewWindow()

        XCTAssertThrowsError(try other.activateFileSession(url: link)) { error in
            XCTAssertTrue(error is DocumentShownInAnotherWindow)
        }
        XCTAssertTrue(other.isEmptyWorkspaceWindow)
    }

    func testAnUnreadableDocumentDoesNotAttachItsRootToTheEmptyWindow() async throws {
        attachLaunchScene()
        let root = try makeRoot("blog", files: ["a.md": "alpha"])
        try await openRoot(root, in: primary)
        let file = root.appendingPathComponent("bad.md")
        try Data([0xFF]).write(to: file)
        let other = try openNewWindow()
        let before = other.workspaceRootContext

        other.routeOpen(file)

        XCTAssertEqual(other.presentedError?.title, "Could Not Open File")
        XCTAssertTrue(other.isEmptyWorkspaceWindow)
        XCTAssertTrue(other.workspaceRootContext === before)
        XCTAssertEqual(primary.workspaceRootContext.facades.count, 1)
    }

    func testParentAliasesOpenAnchoredInTheExistingRoot() async throws {
        attachLaunchScene()
        let root = try makeRoot("Café", files: ["a.md": "a", "b.md": "b", "c.md": "c", "d.md": "d"])
        try await openRoot(root, in: primary)
        primary.openWorkspaceFile(root.appendingPathComponent("a.md"))
        let link = directory.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        var aliases = [link.appendingPathComponent("b.md"), directory.appendingPathComponent("Cafe\u{301}/c.md")]
        if try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames == false
        {
            aliases.append(directory.appendingPathComponent("CAFÉ/d.md"))
        }
        for alias in aliases {
            let other = try openNewWindow()
            other.routeOpen(alias)
            XCTAssertTrue(other.workspaceRootContext === primary.workspaceRootContext, alias.path)
            XCTAssertNotNil(other.anchoredSessionFileBinding(for: other.shownSession), alias.path)
            XCTAssertEqual(other.shownSession.fileURL?.lastPathComponent, alias.lastPathComponent)
        }
    }

    /// Trace S4: a folder beside a window that shows a document.
    func testAFolderOpensInTheEventSceneBesideABusyWindow() async throws {
        attachLaunchScene()
        try primary.open(url: write("E.md", "echo"), rememberAsLastOpened: false, preserveWorkspace: false)
        let root = try makeRoot("blog", files: ["a.md": "alpha"])
        bringToFront(primary)

        let event = deliver(root)
        attach(event)

        event.facade.workspaceWatcher?.stop()
        // Opening a folder installs an empty tree synchronously, even if the scan later fails.
        let reload = try XCTUnwrap(event.facade.workspaceReloadTask)
        await reload.value
        XCTAssertEqual(event.facade.workspaceRootURL, root)
        XCTAssertEqual(event.facade.workspaceInstalledCaptureGeneration, event.facade.workspaceGeneration)
        XCTAssertEqual(event.facade.workspaceTree?.selectedNode?.relativePath, "a.md")
        XCTAssertEqual(event.facade.shownSession.text, "alpha")
        XCTAssertNil(event.facade.presentedError)
        XCTAssertEqual(primary.shownSession.text, "echo")
        XCTAssertEqual(sceneRequests, 0)
    }

    /// Smoke row 4, trace S5 (W6 bullet 8b).
    func testAFileInsideAnOpenRootOpensAnchoredInTheEventScene() async throws {
        attachLaunchScene()
        let root = try makeRoot("blog", files: ["a.md": "alpha", "posts/d.md": "delta"])
        try await openRoot(root, in: primary)
        primary.openWorkspaceFile(root.appendingPathComponent("a.md"))
        try await waitUntil("window 1 shows a.md") { self.primary.shownSession.text == "alpha" }
        bringToFront(primary)

        let event = deliver(root.appendingPathComponent("posts/d.md"))
        attach(event)

        XCTAssertEqual(event.facade.shownSession.text, "delta")
        XCTAssertTrue(event.facade.workspaceRootContext === primary.workspaceRootContext)
        let binding = try XCTUnwrap(event.facade.anchoredSessionFileBinding(for: event.facade.shownSession))
        XCTAssertEqual(binding.location.rootAuthority, primary.workspaceSearchRootAuthority)
        XCTAssertEqual(primary.shownSession.text, "alpha")
        XCTAssertEqual(sceneRequests, 0)
    }

    func testAFileInsideAnOpenRootReusesAnEmptyFrontmostWindowAndTheEventSceneCloses() async throws {
        attachLaunchScene()
        let root = try makeRoot("blog", files: ["a.md": "alpha", "b.md": "beta"])
        try await openRoot(root, in: primary)
        primary.openWorkspaceFile(root.appendingPathComponent("a.md"))
        try await waitUntil("window 1 shows a.md") { self.primary.shownSession.text == "alpha" }
        let empty = try openNewWindow()
        bringToFront(empty)

        let event = deliver(root.appendingPathComponent("b.md"))

        XCTAssertEqual(empty.shownSession.text, "beta")
        XCTAssertTrue(empty.workspaceRootContext === primary.workspaceRootContext)
        XCTAssertNotNil(empty.anchoredSessionFileBinding(for: empty.shownSession))
        XCTAssertEqual(sceneRequests, 1, "only the New Window above asked for a scene")
        attach(event)
        try await waitUntilClosed(event.facade, "the unused event window closes")
    }

    func testAnUnsupportedFileIsRefusedInTheFrontmostWindowAndTheEventSceneCloses() async throws {
        attachLaunchScene()
        bringToFront(primary)

        let event = try deliver(write("notes.txt", "plain"))

        XCTAssertEqual(primary.presentedError?.title, "Could Not Open File")
        XCTAssertTrue(primary.isEmptyWorkspaceWindow)
        attach(event)
        try await waitUntilClosed(event.facade, "the unused event window closes")
        XCTAssertEqual(sceneRequests, 0)
    }

    func testAnOverlappingRootIsRefusedInTheFrontmostWindowAndTheEventSceneCloses() async throws {
        attachLaunchScene()
        let root = try makeRoot("blog", files: ["posts/a.md": "alpha"])
        let other = try openNewWindow()
        try await openRoot(root, in: other)
        try primary.open(url: write("A.md", "alpha"), rememberAsLastOpened: false, preserveWorkspace: false)
        bringToFront(primary)
        let requestsBefore = sceneRequests

        let event = deliver(root.appendingPathComponent("posts", isDirectory: true))

        XCTAssertNotNil(primary.presentedError?.showWindow, "the refusal offers to show the other window")
        XCTAssertEqual(other.workspaceRootURL?.lastPathComponent, "blog")
        attach(event)
        try await waitUntilClosed(event.facade, "the unused event window closes")
        XCTAssertEqual(sceneRequests, requestsBefore, "no window appears for a refused root")
    }

    /// The owner smoke's sequence end to end (trace S1–S5), with each window that comes
    /// forward ordered front as AppKit would.
    func testTheReportedFiveStepSequenceLeavesOneWindowPerOpenAndNoBlankWindow() async throws {
        attachLaunchScene()
        KeyWindowRouter.shared.testingAppIsActive = false
        let echo = try write("E.md", "echo")
        let root = try makeRoot("blog", files: ["a.md": "alpha", "posts/d.md": "delta"])

        bringToFront(primary)
        let first = deliver(echo)
        attach(first)
        try await waitUntilClosed(first.facade, "S1's event window closes")

        let second = try deliver(write("F.md", "foxtrot"))
        attach(second)
        XCTAssertEqual(second.facade.shownSession.text, "foxtrot")
        bringToFront(second.facade)

        let third = deliver(echo)
        XCTAssertTrue(KeyWindowRouter.shared.focusedWindowState === primary.windowState)
        attach(third)
        try await waitUntilClosed(third.facade, "S3's event window closes")
        bringToFront(primary)

        let fourth = deliver(root)
        attach(fourth)
        fourth.facade.workspaceWatcher?.stop()
        let reload = try XCTUnwrap(fourth.facade.workspaceReloadTask)
        bringToFront(fourth.facade)

        // Deliver S5 on the same main-actor turn, before S4 can install its first snapshot.
        XCTAssertNil(fourth.facade.workspaceInstalledCaptureGeneration)
        let fifth = deliver(root.appendingPathComponent("posts/d.md"))
        attach(fifth)
        let delta = fifth.facade.shownSession
        XCTAssertEqual(delta.text, "delta")
        XCTAssertTrue(fifth.facade.workspaceRootContext === fourth.facade.workspaceRootContext)

        await reload.value
        XCTAssertEqual(fourth.facade.workspaceInstalledCaptureGeneration, fourth.facade.workspaceGeneration)
        XCTAssertEqual(fourth.facade.workspaceTree?.selectedNode?.relativePath, "a.md")
        XCTAssertEqual(fourth.facade.shownSession.text, "alpha")
        XCTAssertTrue(fifth.facade.shownSession === delta)
        XCTAssertEqual(fifth.facade.shownSession.text, "delta")
        XCTAssertEqual(fifth.facade.workspaceTree?.selectedNode?.relativePath, "posts/d.md")
        XCTAssertTrue(fifth.facade.workspaceRootContext === fourth.facade.workspaceRootContext)
        let binding = try XCTUnwrap(fifth.facade.anchoredSessionFileBinding(for: delta))
        XCTAssertEqual(binding.location.rootAuthority, fourth.facade.workspaceSearchRootAuthority)
        let attached = attachedFacades
        XCTAssertEqual(attached.count, 4, "E, F, the folder, and D")
        XCTAssertFalse(attached.contains { $0.isEmptyWorkspaceWindow }, "no blank window is left")
        XCTAssertTrue(attached.contains { $0 === primary })
        XCTAssertFalse(attached.contains { $0.presentedError != nil })
        XCTAssertEqual(primary.shownSession.text, "echo")
        XCTAssertEqual(second.facade.shownSession.text, "foxtrot")
        XCTAssertFalse(WorkspaceWindowRequests.shared.hasWaitingRequests)
        XCTAssertEqual(sceneRequests, 0)
    }
}
