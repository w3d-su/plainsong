import Foundation
@testable import Plainsong
import XCTest

/// An autosave belongs to one document, whichever window shows it or closes.
@MainActor
final class WindowAutosaveAppTests: XCTestCase {
    private var directory: URL!
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "WindowAutosave-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.set(0.05, forKey: "Plainsong.settings.autosaveIntervalSeconds")
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WindowAutosave-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        KeyWindowRouter.shared.resetForTesting()
        WindowOpenAdmission.resetForTesting()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    func testBackgroundAutosaveSurvivesAfterAllWindowsClose() async throws {
        let fileURL = try write("autosave.md", "initial\n")
        let primary = makePrimary()
        try primary.activateFileSession(url: fileURL)
        let session = primary.shownSession
        primary.replaceDocumentText("edited before close\n", in: session)

        KeyWindowRouter.shared.closeFacade(primary)
        let task = try XCTUnwrap(primary.registry.sessionAutosaveTasks[ObjectIdentifier(session)])
        await task.task.value

        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "edited before close\n")
    }

    func testCancellingAnotherWindowsAutosaveKeepsTheHomeWindowsTimer() throws {
        let primary = makePrimary()
        KeyWindowRouter.shared.testingPin = primary
        try primary.activateFileSession(url: write("home.md", "home\n"))
        let second = primary.makeSiblingFacade(admitsFileOperations: true)
        try second.open(url: write("other.md", "other\n"), rememberAsLastOpened: false, preserveWorkspace: true)
        defer { primary.closeWorkspace(); second.closeWorkspace() }
        primary.replaceDocumentText("unsaved\n", in: primary.shownSession)
        primary.scheduleAutosave()
        XCTAssertNotNil(primary.registry.autosaveTask)

        second.cancelAutosave(for: second.shownSession)
        XCTAssertNotNil(primary.registry.autosaveTask, "The timer belongs to the home window's document")
        second.cancelAutosave(for: primary.shownSession)
        XCTAssertNil(primary.registry.autosaveTask)
    }

    private func makePrimary() -> AppState {
        AppState(shouldRestoreLastOpenedFile: false, userDefaults: defaults)
    }

    private func write(_ name: String, _ contents: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }
}
