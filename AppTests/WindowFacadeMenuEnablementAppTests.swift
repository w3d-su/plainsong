import Combine
import Foundation
@testable import Plainsong
import XCTest

/// W5 bullet 4: Save enablement follows the key façade without menu churn.
@MainActor
final class WindowFacadeMenuEnablementAppTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""
    private var directory: URL!

    override func setUp() async throws {
        suiteName = "WindowFacadeMenu-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WindowFacadeMenu-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        KeyWindowRouter.shared.resetForTesting()
        WindowOpenAdmission.resetForTesting()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    func testBackgroundSaveAndRegistryFencesUpdateSaveWithoutMenuChurn() async throws {
        let primary = makePrimary()
        let second = primary.makeSiblingFacade(admitsFileOperations: true)
        let file = try write("active.md", "hello\n")
        try second.open(url: file, rememberAsLastOpened: false, preserveWorkspace: true)
        try await waitUntilMenu("opened file can save") { second.canSave }
        KeyWindowRouter.shared.testingPin = second
        // Export depends on the real key window, which may change while this test counts.
        second.exportHTMLOperations.panelWindowProvider = { nil }
        let menu = MenuBarState()
        let saveMenu = menu.saveMenu
        XCTAssertTrue(saveMenu.snapshot.canSave)
        var menuPublishes = 0
        var savePublishes = 0
        let subscriptions = [
            menu.$snapshot.dropFirst().sink { _ in menuPublishes += 1 },
            saveMenu.$snapshot.dropFirst().sink { _ in savePublishes += 1 },
        ]
        defer { subscriptions.forEach { $0.cancel() } }

        let identity = ObjectIdentifier(second.shownSession)
        second.workspaceMutationWriteFences.insert(identity)
        try await settleMenu()
        XCTAssertFalse(saveMenu.snapshot.canSave)
        XCTAssertEqual(savePublishes, 1)

        primary.updateWorkspaceSearchQueryText("noise")
        try await settleMenu()
        XCTAssertEqual(savePublishes, 1, "a background window must not refresh Save")

        second.workspaceMutationWriteFences.remove(identity)
        try await settleMenu()
        XCTAssertTrue(saveMenu.snapshot.canSave)
        XCTAssertEqual(savePublishes, 2)

        second.indeterminateWorkspaceMutationSessions.insert(identity)
        try await settleMenu()
        XCTAssertFalse(saveMenu.snapshot.canSave)
        second.indeterminateWorkspaceMutationSessions.remove(identity)
        try await settleMenu()
        XCTAssertTrue(saveMenu.snapshot.canSave)

        second.workspaceMutationOperationRecoveryLoadFailed = true
        try await settleMenu()
        XCTAssertFalse(saveMenu.snapshot.canSave)
        second.workspaceMutationOperationRecoveryLoadFailed = false
        try await settleMenu()
        XCTAssertTrue(saveMenu.snapshot.canSave)

        XCTAssertEqual(menuPublishes, 0, "Save enablement must not rebuild the rest of the menu")
        let savesBeforeRecents = savePublishes
        second.recentItemURLs = [file]
        try await settleMenu()
        XCTAssertEqual(menu.snapshot.recentItemURLs, [file])
        XCTAssertEqual(menuPublishes, 1)
        primary.updateWorkspaceSearchQueryText("more-noise")
        try await settleMenu()
        XCTAssertEqual(menuPublishes, 1, "a background window must not rebuild the menu")
        XCTAssertEqual(savePublishes, savesBeforeRecents)

        second.isSaving = true
        second.registry.noteMenuEnablementDidChange()
        try await settleMenu()
        XCTAssertFalse(saveMenu.snapshot.canSave)
        second.isSaving = false
        second.registry.noteMenuEnablementDidChange()
        try await settleMenu()
        XCTAssertTrue(saveMenu.snapshot.canSave)

        second.replaceDocumentText("hello!\n")
        try primary.save(session: second.shownSession)
        try await settleMenu()
        XCTAssertFalse(second.shownSession.isDirty)
        XCTAssertTrue(saveMenu.snapshot.canSave)
        XCTAssertEqual(menuPublishes, 1, "an edit and its save change no fact in the rest of the menu")
        XCTAssertEqual(
            try String(contentsOf: file, encoding: .utf8),
            "hello!\n"
        )
    }

    /// Review should-fix 11: every registry input `canSave` reads re-reads Save enablement,
    /// not only fences and quarantine.
    func testExternalChangeAndDetachmentInputsUpdateSave() async throws {
        let primary = makePrimary()
        let second = primary.makeSiblingFacade(admitsFileOperations: true)
        let file = try write("pending.md", "hello\n")
        try second.open(url: file, rememberAsLastOpened: false, preserveWorkspace: true)
        try await waitUntilMenu("opened file can save") { second.canSave }
        KeyWindowRouter.shared.testingPin = second
        let menu = MenuBarState()
        XCTAssertTrue(menu.saveMenu.snapshot.canSave)
        let url = try XCTUnwrap(second.sessionStateURL(for: second.shownSession))

        second.registry.pendingExternalTexts[url] = "from disk"
        try await settleMenu()
        XCTAssertFalse(menu.saveMenu.snapshot.canSave)
        second.registry.pendingExternalTexts[url] = nil
        try await settleMenu()
        XCTAssertTrue(menu.saveMenu.snapshot.canSave)

        second.registry.detachedSessionURLs.insert(url)
        try await settleMenu()
        XCTAssertFalse(menu.saveMenu.snapshot.canSave)
        second.registry.detachedSessionURLs.remove(url)
        try await settleMenu()
        XCTAssertTrue(menu.saveMenu.snapshot.canSave)
        primary.dismissError()
    }

    private func settleMenu() async throws {
        try await Task.sleep(nanoseconds: 50_000_000)
    }

    private func waitUntilMenu(
        _ description: String,
        timeoutNanoseconds: UInt64 = 2_000_000_000,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let start = DispatchTime.now().uptimeNanoseconds
        while DispatchTime.now().uptimeNanoseconds - start < timeoutNanoseconds {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for \(description)")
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
