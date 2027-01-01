import Foundation
import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

/// Opening a file alone must not cost a window its folder when another folder holds the file.
@MainActor
final class SecondWindowFolderAppTests: XCTestCase {
    private var directory: URL!
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "SecondWindowFolder-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(suiteName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        KeyWindowRouter.shared.resetForTesting()
        WindowOpenAdmission.resetForTesting()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    /// The folder of the other window owns the document, so this window cannot show it alone.
    /// The refusal used to come after this window's own folder was closed.
    func testOpeningAFileOfAnotherWindowsFolderKeepsThisWindowsWorkspace() async throws {
        for otherWindowStillShowsIt in [true, false] {
            let name = otherWindowStillShowsIt ? "shown" : "hidden"
            let primary = makePrimary()
            let second = primary.makeSiblingFacade(admitsFileOperations: true)
            let root = try makeRoot("\(name)-root", file: "B.md", contents: "beta\n")
            let otherRoot = try makeRoot("\(name)-other", file: "top.md", contents: "top\n")
            let nested = try makeRoot("\(name)-other/sub", file: "C.md", contents: "gamma\n")
                .appendingPathComponent("C.md")
            try primary.openWorkspace(url: root, rememberAsLastOpened: false)
            try second.openWorkspace(url: otherRoot, rememberAsLastOpened: false)
            try await waitUntilInstalled([primary, second])
            defer {
                primary.closeWorkspace()
                second.closeWorkspace()
            }
            primary.openWorkspaceFile(root.appendingPathComponent("B.md"))
            second.openWorkspaceFile(nested)
            XCTAssertEqual(second.shownSession.text, "gamma\n")
            if !otherWindowStillShowsIt { second.openWorkspaceFile(otherRoot.appendingPathComponent("top.md")) }
            let shown = (primary.shownSession, second.shownSession)

            XCTAssertThrowsError(try primary.open(url: nested, rememberAsLastOpened: false, preserveWorkspace: false))

            XCTAssertEqual(primary.workspaceRootURL?.lastPathComponent, "\(name)-root")
            XCTAssertTrue(primary.shownSession === shown.0)
            XCTAssertTrue(second.shownSession === shown.1)
        }
    }

    /// Leaving a shared folder keeps its documents, so the same file cannot open alone either.
    func testOpeningANestedFileOfASharedFolderKeepsTheWorkspace() async throws {
        let primary = makePrimary()
        let second = primary.makeSiblingFacade(admitsFileOperations: true)
        let root = try makeRoot("shared", file: "top.md", contents: "top\n")
        let nested = try makeRoot("shared/sub", file: "C.md", contents: "gamma\n").appendingPathComponent("C.md")
        try primary.openWorkspace(url: root, rememberAsLastOpened: false)
        try second.openWorkspace(url: root, rememberAsLastOpened: false)
        try await waitUntilInstalled([primary, second])
        defer {
            primary.closeWorkspace()
            second.closeWorkspace()
        }
        primary.openWorkspaceFile(nested)
        let gamma = primary.shownSession
        XCTAssertEqual(gamma.text, "gamma\n")

        XCTAssertThrowsError(try primary.open(url: nested, rememberAsLastOpened: false, preserveWorkspace: false))

        XCTAssertEqual(primary.workspaceRootURL?.lastPathComponent, "shared")
        XCTAssertTrue(primary.shownSession === gamma)
    }

    /// Only this window holds the folder: closing it releases the document, which then opens alone.
    func testOpeningANestedFileOfThisWindowsOwnFolderStillWorks() async throws {
        let primary = makePrimary()
        let root = try makeRoot("own", file: "top.md", contents: "top\n")
        let nested = try makeRoot("own/sub", file: "C.md", contents: "gamma\n").appendingPathComponent("C.md")
        try primary.openWorkspace(url: root, rememberAsLastOpened: false)
        try await waitUntilInstalled([primary])
        primary.openWorkspaceFile(nested)

        try primary.open(url: nested, rememberAsLastOpened: false, preserveWorkspace: false)

        XCTAssertNil(primary.workspaceRootURL)
        XCTAssertEqual(primary.shownSession.text, "gamma\n")
    }

    func testOpeningAFileWithAPendingRecoveryInAnotherFolderKeepsTheWorkspace() async throws {
        for otherWindowShowsIt in [false, true] {
            let primary = makePrimary()
            let second = primary.makeSiblingFacade(admitsFileOperations: true)
            let root = try makeRoot("open-\(otherWindowShowsIt)", file: "top.md", contents: "top\n")
            let elsewhere = try makeRoot("elsewhere-\(otherWindowShowsIt)", file: "x.md", contents: "x\n")
            let file = elsewhere.appendingPathComponent("x.md")
            try primary.openWorkspace(url: root, rememberAsLastOpened: false)
            if otherWindowShowsIt {
                try second.openWorkspace(url: elsewhere, rememberAsLastOpened: false)
                try await waitUntilInstalled([second])
                second.openWorkspaceFile(file)
                XCTAssertEqual(second.shownSession.text, "x\n")
            }
            try await waitUntilInstalled([primary])
            let recoveryID = UUID()
            primary.workspaceMutationRecoveries[recoveryID] = try .creation(WorkspaceCreationRecoveryContext(
                id: recoveryID, destination: WorkspaceFileSystemRootAuthority(rootURL: elsewhere)
                    .location(relativePath: "x.md"),
                kind: .file, parentExpectation: nil, isPlanned: false, reason: .namespaceChanged,
                recoveryState: .unknown
            ))

            XCTAssertThrowsError(try primary.open(url: file, rememberAsLastOpened: false, preserveWorkspace: false))

            XCTAssertEqual(primary.workspaceRootURL?.lastPathComponent, root.lastPathComponent)
            primary.workspaceMutationRecoveries[recoveryID] = nil
            primary.closeWorkspace()
            second.closeWorkspace()
        }
    }

    // MARK: - Support

    private func makePrimary() -> AppState {
        AppState(shouldRestoreLastOpenedFile: false, userDefaults: defaults)
    }

    private func makeRoot(_ name: String, file: String, contents: String) throws -> URL {
        let root = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: root.appendingPathComponent(file))
        return root
    }

    private func waitUntilInstalled(_ facades: [AppState]) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !facades.allSatisfy({
            $0.workspaceInstalledCaptureGeneration == $0.workspaceGeneration && $0.workspaceSearchRootAuthority != nil
        }) {
            guard ContinuousClock.now < deadline else { return XCTFail("The folders did not install") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
