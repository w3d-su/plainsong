import AppKit
import CryptoKit
import MarkdownCore
@testable import Plainsong
import XCTest

@MainActor
final class UpdateRecoveryAppTests: XCTestCase {
    func testWarmRecoverySurvivesRefusedTerminationAndRelaunch() throws {
        let environment = ProcessInfo.processInfo.environment
        let phase = environment["PLAINSONG_RECOVERY_PHASE"]
        let manager = FileManager.default
        let root: URL
        if let phase {
            let run = try XCTUnwrap(environment["PLAINSONG_RECOVERY_RUN"].flatMap(UUID.init(uuidString:)))
            guard ["prepare", "relaunch"].contains(phase),
                  Bundle.main.bundleIdentifier == "app.plainsong.editor.updategate-\(run.uuidString.lowercased())"
            else {
                return XCTFail("Two-process recovery requires the isolated update test host")
            }
            root = try manager.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
            ).appendingPathComponent("Recovery-\(run.uuidString)", isDirectory: true)
        } else {
            root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        }
        if phase != "relaunch" {
            try manager.createDirectory(at: root, withIntermediateDirectories: false)
        }
        let fixture = UpdateRecoveryFixture(root: root.resolvingSymlinksInPath())
        defer {
            if phase != "prepare" {
                try? manager.removeItem(at: root)
            }
        }
        if phase != "relaunch" {
            try fixture.refuseThenAllowTermination()
        }
        if phase != "prepare" {
            try fixture.verifyRelaunch()
        }
    }
}

@MainActor
private struct UpdateRecoveryFixture {
    let root: URL
    private var warmURL: URL {
        root.appendingPathComponent("warm.md")
    }

    private var shownURL: URL {
        root.appendingPathComponent("shown.md")
    }

    private var store: WorkspaceMutationTextRecoveryStore {
        WorkspaceMutationTextRecoveryStore(directoryURL: root.appendingPathComponent("records", isDirectory: true))
    }

    private let source = "暖存 e\u{0301} 🧑🏽‍💻\r\nlast line\n"
    private let original = Data("original".utf8)
    private let edit = "save on retry"

    private func makeState() throws -> AppState {
        try AppState(
            lastOpenedFileStore: DebugLastOpenedFileStore(),
            recentItemStore: DebugRecentItemStore(),
            workspaceMutationOperationRecoveryStore: TransientMutationOperationStore(),
            workspaceMutationTextRecoveryStore: store,
            shouldRestoreLastOpenedFile: true,
            userDefaults: XCTUnwrap(UserDefaults(suiteName: "UpdateRecovery-\(UUID().uuidString)"))
        )
    }

    func refuseThenAllowTermination() throws {
        try original.write(to: warmURL)
        try original.write(to: shownURL)
        let state = try makeState()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        KeyWindowRouter.shared.attach(window, to: state)
        defer { window.close() }
        try state.activateFileSession(url: warmURL)
        let warm = state.shownSession
        try state.activateFileSession(url: shownURL)
        let shown = state.shownSession
        try FileManager.default.removeItem(at: warmURL)
        state.detachedSessionURLs.insert(warmURL)
        state.installWorkspaceMutationTextRecovery(for: warm, originalURL: warmURL, reason: .trash)
        try state.persistWorkspaceMutationTextRecovery(for: warm)
        XCTAssertEqual(try store.load().map { Data($0.source.utf8) }, [original])
        state.applyDocumentText(source, to: warm)
        state.applyDocumentText(edit, to: shown)
        defer { state.workspaceMutationTextRecoveryTasks[ObjectIdentifier(warm)]?.cancel() }
        let context = try XCTUnwrap(state.workspaceMutationTextRecoveryContexts[ObjectIdentifier(warm)])
        let revision = state.workspaceMutationTextRecoveryLogicalRevision(for: warm, context: context)
        let delegate = PlainsongApplicationDelegate()
        delegate.appState = state
        state.workspaceMutationWriteFences.insert(ObjectIdentifier(shown))

        func assertWarm() {
            XCTAssertTrue(state.shownSession === shown)
            XCTAssertTrue(state.registry.isShownByAnyWindow(shown))
            XCTAssertFalse(state.registry.isShownByAnyWindow(warm))
            XCTAssertTrue(state.registry.isWarmSession(warm, at: warmURL))
            XCTAssertTrue(warm.isDirty)
            XCTAssertEqual(Data(warm.text.utf8), Data(source.utf8))
        }
        assertWarm()
        XCTAssertTrue(shown.isDirty)
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateCancel)
        XCTAssertEqual(state.presentedError?.title, "Could Not Quit")
        XCTAssertTrue(shown.isDirty)
        XCTAssertEqual(shown.text, edit)
        XCTAssertEqual(try Data(contentsOf: shownURL), original)
        assertWarm()
        try verifyDisk("refused", id: context.recoveryID, revision: revision)

        state.workspaceMutationWriteFences.remove(ObjectIdentifier(shown))
        state.dismissError()
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApp), .terminateNow)
        assertWarm()
        XCTAssertFalse(shown.isDirty)
        XCTAssertEqual(try Data(contentsOf: shownURL), Data(edit.utf8))
        try verifyDisk("accepted", id: context.recoveryID, revision: revision)
    }

    func verifyRelaunch() throws {
        let state = try makeState()
        state.restoreLastOpenedFileIfNeeded()
        let restored = state.shownSession
        let context = try XCTUnwrap(state.workspaceMutationTextRecoveryContexts[ObjectIdentifier(restored)])
        XCTAssertEqual(state.missingFilePrompt?.fileURL, warmURL)
        XCTAssertTrue(restored.isDirty)
        XCTAssertEqual(Data(restored.text.utf8), Data(source.utf8))
        XCTAssertEqual(try Data(contentsOf: shownURL), Data(edit.utf8))
        try verifyDisk("restored", id: context.recoveryID, revision: XCTUnwrap(context.persistedRevision))
    }

    private func verifyDisk(_ phase: String, id: UUID, revision: Int) throws {
        let records = try store.load()
        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.id, id)
        XCTAssertEqual(record.revision, revision)
        XCTAssertEqual(record.originalURL, warmURL)
        XCTAssertEqual(record.reason, .trash)
        let bytes = Data(record.source.utf8)
        XCTAssertEqual(bytes, Data(source.utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: warmURL.path))
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        print(
            "U-G5 \(phase) pid=\(ProcessInfo.processInfo.processIdentifier) id=\(record.id) " +
                "revision=\(record.revision) bytes=\(bytes.count) sha256=\(digest)"
        )
    }
}
