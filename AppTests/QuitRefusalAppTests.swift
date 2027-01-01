import AppKit
@testable import Plainsong
import XCTest

/// A quit that a failed save refuses is explained to the user.
@MainActor
final class QuitRefusalAppTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""
    private var directory: URL!
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        KeyWindowRouter.shared.resetForTesting()
        suiteName = "QuitRefusal-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuitRefusal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for window in windows {
            window.orderOut(nil)
        }
        windows = []
        KeyWindowRouter.shared.resetForTesting()
        WindowOpenAdmission.resetForTesting()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    /// The refusal of a quit whose last save failed must reach the user with every window closed.
    func testQuitRefusedByAFailedSaveExplainsItselfWithNoWindow() throws {
        let owner = makePrimary()
        _ = WindowFacadeHolder(owner: owner)
        KeyWindowRouter.shared.attach(makeWindow(), to: owner)
        let post = try write("post.md", "saved\n")
        try owner.activateFileSession(url: post)
        owner.replaceDocumentText("unsaved\n")
        owner.registry.anchoredFileSaveOverride = { _, _, _ in throw SaveProbeError() }
        KeyWindowRouter.shared.closeFacade(owner)
        owner.presentedError = nil
        var opened = 0
        WorkspaceSceneReopener.shared.installOpenScene { opened += 1 }

        assertQuitRefused(owner, saving: "unsaved\n", to: post)
        XCTAssertEqual(opened, 1, "a window opens to show why Plainsong did not quit")

        _ = WindowFacadeHolder(owner: owner)
        KeyWindowRouter.shared.attach(makeWindow(), to: owner)
        XCTAssertEqual(owner.presentedError?.title, "Could Not Quit")
        XCTAssertTrue(owner.shownSession.isDirty)
    }

    /// A background document's failed save is explained in the window that is open.
    func testQuitRefusedByAWarmDocumentsFailedSaveSaysItCouldNotQuit() throws {
        let owner = makePrimary()
        _ = WindowFacadeHolder(owner: owner)
        KeyWindowRouter.shared.attach(makeWindow(), to: owner)
        let warm = try write("warm.md", "saved\n")
        try owner.activateFileSession(url: warm)
        owner.replaceDocumentText("unsaved\n")
        let shown = try write("shown.md", "shown\n")
        try owner.activateFileSession(url: shown)
        XCTAssertEqual(owner.shownSession.fileURL?.standardizedFileURL, shown.standardizedFileURL)

        assertQuitRefused(owner, saving: "unsaved\n", to: warm)

        XCTAssertEqual(owner.presentedError?.title, "Could Not Quit")
        XCTAssertTrue(KeyWindowRouter.shared.focusedWindowState === owner.windowState)
    }

    private func assertQuitRefused(
        _ owner: AppState, saving text: String, to url: URL, file: StaticString = #filePath, line: UInt = #line
    ) {
        // Start recording here so a save during window close cannot satisfy the quit check.
        var attempts: [(url: URL, text: String)] = []
        let previousOverride = owner.registry.anchoredFileSaveOverride
        defer { owner.registry.anchoredFileSaveOverride = previousOverride }
        owner.registry.anchoredFileSaveOverride = { source, location, _ in
            attempts.append((location.fileURL, source))
            throw SaveProbeError()
        }

        XCTAssertFalse(owner.prepareForTermination(), file: file, line: line)
        XCTAssertEqual(attempts.count, 1, file: file, line: line)
        XCTAssertEqual(attempts.first?.url.standardizedFileURL, url.standardizedFileURL, file: file, line: line)
        XCTAssertEqual(attempts.first?.text, text, file: file, line: line)
    }

    private func makePrimary() -> AppState {
        AppState(shouldRestoreLastOpenedFile: false, userDefaults: defaults)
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

    private func write(_ name: String, _ contents: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }
}

private struct SaveProbeError: Error {}
