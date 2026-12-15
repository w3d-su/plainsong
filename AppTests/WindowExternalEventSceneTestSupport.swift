import AppKit
import MarkdownCore
@testable import Plainsong
import XCTest

/// Shared fixture for the scene SwiftUI makes for each Finder, Dock, or `open -a` event
/// (`ExternalEventScene`). `deliver` builds that scene and hands it the URL before its window
/// attaches, in the order the 2026-12-05 trace recorded on the real app. Other scenes are
/// simulated as in `WindowOpenRoutingAppTests`. No launch scene is attached until a test asks.
@MainActor
class WindowExternalEventSceneTestCase: XCTestCase {
    var defaults: UserDefaults!
    var suiteName = ""
    var directory: URL!
    var primary: AppState!
    var lastOpened: MemoryLastOpenedFileStore!
    var scenes: [WindowFacadeHolder] = []
    var windows: [NSWindow] = []
    var sceneRequests = 0
    /// When false, the opener records the request but no scene appears until `attachNextScene`.
    var attachesScenesImmediately = true
    var pendingScenes = 0

    override func setUp() async throws {
        KeyWindowRouter.shared.resetForTesting()
        suiteName = "WindowExternalEventScene-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(suiteName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        lastOpened = MemoryLastOpenedFileStore()
        primary = AppState(
            lastOpenedFileStore: lastOpened,
            recentItemStore: MemoryRecentItemStore(),
            workspaceSearchDebounceNanoseconds: 0,
            shouldRestoreLastOpenedFile: true,
            userDefaults: defaults
        )
        WorkspaceSceneReopener.shared.remember(primary)
        WorkspaceSceneReopener.shared.installOpenScene { [weak self] in
            self?.sceneRequested()
        }
    }

    override func tearDown() async throws {
        for scene in scenes {
            scene.facade.workspaceWatcher?.stop()
        }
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

    // MARK: - Scenes

    /// The launch scene, which claims the app-owned façade.
    @discardableResult
    func attachLaunchScene() -> WindowFacadeHolder {
        let scene = makeScene()
        XCTAssertTrue(scene.facade === primary)
        attach(scene)
        return scene
    }

    func makeScene() -> WindowFacadeHolder {
        let scene = WindowFacadeHolder(owner: primary)
        scenes.append(scene)
        return scene
    }

    /// The scene SwiftUI makes for one external event: it receives the URL before its window
    /// attaches.
    func deliver(_ url: URL) -> WindowFacadeHolder {
        let scene = makeScene()
        scene.openExternalURL(url)
        return scene
    }

    /// Attaches the scene's window the way `WorkspaceWindow` does, with its claim token.
    func attach(_ scene: WindowFacadeHolder) {
        KeyWindowRouter.shared.attach(makeWindow(), to: scene.facade, ownerClaimToken: scene.ownerClaimToken)
    }

    /// A scene the opener asked for that has not appeared yet.
    func makePendingScene() -> WindowFacadeHolder {
        XCTAssertGreaterThan(pendingScenes, 0)
        pendingScenes -= 1
        return makeScene()
    }

    @discardableResult
    func attachNextScene() -> AppState {
        let scene = makePendingScene()
        attach(scene)
        return scene.facade
    }

    func openNewWindow() throws -> AppState {
        let before = scenes.count
        XCTAssertTrue(WorkspaceWindowRequests.shared.openNewWindow(on: primary.registry))
        XCTAssertEqual(scenes.count, before + 1)
        return try XCTUnwrap(scenes.last?.facade)
    }

    var attachedFacades: [AppState] {
        KeyWindowRouter.shared.facades(in: primary.registry).filter {
            KeyWindowRouter.shared.hasAttachedWindow($0)
        }
    }

    func window(of facade: AppState) -> NSWindow? {
        windows.first { KeyWindowRouter.shared.facade(for: $0) === facade }
    }

    func bringToFront(_ facade: AppState) {
        for window in windows where KeyWindowRouter.shared.facade(for: window) != nil {
            window.orderFront(nil)
        }
        window(of: facade)?.orderFront(nil)
    }

    /// Closes the app-owned façade's window through `windowShouldClose`, as its close button does.
    func closeOwnersWindow() throws {
        let window = try XCTUnwrap(window(of: primary))
        window.orderFront(nil)
        window.performClose(nil)
        XCTAssertFalse(KeyWindowRouter.shared.hasAttachedWindow(primary))
    }

    func waitUntilClosed(_ facade: AppState, _ description: String) async throws {
        try await waitUntil(description) { !KeyWindowRouter.shared.hasAttachedWindow(facade) }
    }

    private func sceneRequested() {
        sceneRequests += 1
        if attachesScenesImmediately {
            attach(makeScene())
        } else {
            pendingScenes += 1
        }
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

    // MARK: - Files and waiting

    func write(_ name: String, _ text: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    func makeRoot(_ name: String, files: [String: String]) throws -> URL {
        let root = directory.appendingPathComponent(name, isDirectory: true)
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(text.utf8).write(to: url)
        }
        return root
    }

    func openRoot(_ root: URL, in facade: AppState) async throws {
        try facade.openWorkspace(url: root, rememberAsLastOpened: false)
        await facade.workspaceReloadTask?.value
        try await waitUntil("the root installs") {
            facade.workspaceInstalledCaptureGeneration == facade.workspaceGeneration
                && facade.workspaceTree != nil
        }
        facade.workspaceWatcher?.stop()
    }

    /// Lets deferred closes and the window's own updates run.
    func settle() async {
        for _ in 0 ..< 10 {
            await Task.yield()
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    func waitUntil(_ description: String, condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for \(description)")
        throw CocoaError(.userCancelled)
    }
}
