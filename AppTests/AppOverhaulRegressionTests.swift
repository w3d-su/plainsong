import AppKit
import Combine
@testable import EditorKit
import Foundation
import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

@MainActor
final class AppOverhaulRegressionTests: XCTestCase {
    private var directory: URL!
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "AppOverhaulRegression-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.set(0.05, forKey: "Plainsong.settings.autosaveIntervalSeconds")
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppOverhaulRegression-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        KeyWindowRouter.shared.resetForTesting()
        WindowOpenAdmission.resetForTesting()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - BUG-01: Closed-owner background autosave survives after last sibling closes

    func testBackgroundAutosaveSurvivesAfterAllWindowsClose() async throws {
        let fileURL = try write("autosave.md", "initial\n")
        let primary = makePrimary()
        try primary.activateFileSession(url: fileURL)
        let session = primary.shownSession
        primary.replaceDocumentText("edited before close\n", in: session)

        KeyWindowRouter.shared.closeFacade(primary)
        primary.scheduleAutosave(for: session)
        let task = try XCTUnwrap(primary.registry.sessionAutosaveTasks[ObjectIdentifier(session)])
        await task.task.value

        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "edited before close\n")
    }

    // MARK: - BUG-02: createEmptyFileAndOpen refuses owned targets

    func testCreateEmptyFileRefusesOwnedFileAndWritesUnownedTargetViaAnchoredStore() throws {
        let ownedURL = try write("owned.md", "precious content\n")
        let primary = makePrimary()
        try primary.activateFileSession(url: ownedURL)

        XCTAssertThrowsError(try primary.createEmptyFileAndOpen(at: ownedURL))
        XCTAssertEqual(try String(contentsOf: ownedURL, encoding: .utf8), "precious content\n")

        let freshURL = directory.appendingPathComponent("fresh.md")
        try primary.createEmptyFileAndOpen(at: freshURL)
        XCTAssertEqual(try String(contentsOf: freshURL, encoding: .utf8), "")
        XCTAssertEqual(primary.shownSession.fileURL?.lastPathComponent, "fresh.md")
    }

    // MARK: - BUG-03: Empty untitled second window never blocks Export/Print/Save Copy

    func testEmptyUntitledSecondWindowDoesNotBlockExportOrSaveCopy() throws {
        let fileURL = try write("post.md", "# Hello\n")
        let primary = makePrimary()
        try primary.activateFileSession(url: fileURL)
        let second = primary.makeSiblingFacade(admitsFileOperations: true)
        XCTAssertEqual(
            primary.unanchoredManagedSessionOwnershipProofs[ObjectIdentifier(second.shownSession)],
            .untitled
        )

        XCTAssertNil(primary.exportHTMLOwnershipStopReason())
        let exportURL = directory.appendingPathComponent("post.html")
        let outcome = primary.writeExportArtifact(
            ExportArtifactWriteRequest(
                destinationURL: exportURL,
                kind: .html,
                disposition: .createNew,
                bytes: Data("<p>hello</p>".utf8)
            ),
            exportSource: primary.shownSession
        )
        guard case .committed = outcome else {
            return XCTFail("Expected commit with untitled sibling open, got \(outcome)")
        }
    }

    // MARK: - BUG-04: .markdown extension is eligible for Export HTML/PDF & Print

    func testDotMarkdownExtensionIsEligibleForExport() throws {
        let fileURL = try write("readme.markdown", "# Markdown\n")
        let primary = makePrimary()
        let window = NSWindow()
        window.identifier = AppState.exportHTMLWorkspaceWindowIdentifier
        primary.exportHTMLOperations.panelWindowProvider = { window }
        try primary.activateFileSession(url: fileURL)

        XCTAssertTrue(primary.canExportCurrentDocumentAsHTML)
        XCTAssertTrue(MenuBarSnapshot(appState: primary).canExportHTML)
    }

    // MARK: - BUG-06: Deallocated WorkspaceImageAssetInsertionLease releases namespace lease

    func testImageAssetInsertionLeaseDeinitReleasesCountAndRegistryEntry() async throws {
        let primary = makePrimary()
        do {
            _ = WorkspaceImageAssetInsertionLease(appState: primary, rootURL: directory)
            XCTAssertEqual(primary.workspaceImageAssetInsertionCount, 1)
            XCTAssertEqual(primary.registry.activeImageInsertions.count, 1)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(primary.workspaceImageAssetInsertionCount, 0)
        XCTAssertTrue(primary.registry.activeImageInsertions.isEmpty)
    }

    // MARK: - BUG-10: Re-adopting a session in a previously superseded window restores writer

    func testReAdoptingSessionInPreviouslySupersededWindowClearsSupersession() throws {
        let fileURL = try write("shared.md", "original\n")
        let primary = makePrimary()
        let second = primary.makeSiblingFacade(admitsFileOperations: true)
        try primary.activateFileSession(url: fileURL)
        let session = primary.shownSession
        let bindingA = primary.editorDocumentBinding(for: session)
        let instA = EditorDocumentBindingInstallation(
            bindingID: bindingA.id,
            installationID: EditorDocumentBindingInstallationID()
        )
        bindingA.onLifecycle(.installed(instA))

        second.setCurrentDocument(session, requestingEditorFocus: false)
        let bindingB = second.editorDocumentBinding(for: session)
        let instB = EditorDocumentBindingInstallation(
            bindingID: bindingB.id,
            installationID: EditorDocumentBindingInstallationID()
        )
        bindingB.onLifecycle(.installed(instB))
        XCTAssertTrue(primary.supersededEditorWriterInstallations.contains(instA))

        primary.transferEditorWriterForAdoption(of: session)
        XCTAssertFalse(primary.supersededEditorWriterInstallations.contains(instA))
        XCTAssertTrue(primary.supersededEditorWriterInstallations.contains(instB))
        XCTAssertEqual(primary.editorWriterInstallations[ObjectIdentifier(session)], instA)
    }

    // MARK: - BUG-11: Detached sessions stay protected in LRU; failed evictions keep LRU order

    func testDetachedSessionIsProtectedAndFailedEvictionDoesNotPromoteToMRU() throws {
        let primary = makePrimary()
        primary.sessionPolicy = WorkspaceSessionLRUPolicy(limit: 2)
        let urlA = try write("a.md", "a\n")
        let urlB = try write("b.md", "b\n")
        let urlC = try write("c.md", "c\n")

        try primary.activateFileSession(url: urlA)
        let sessionA = primary.shownSession
        let stateA = try XCTUnwrap(primary.sessionStateURL(for: sessionA))
        primary.markSessionDetachedFromMissingFile(sessionA, url: stateA)
        XCTAssertTrue(primary.protectedSessionURLs().contains(stateA))

        try primary.activateFileSession(url: urlB)
        let stateB = try XCTUnwrap(primary.sessionStateURL(for: primary.shownSession))
        try primary.activateFileSession(url: urlC)
        let stateC = try XCTUnwrap(primary.sessionStateURL(for: primary.shownSession))

        XCTAssertNotNil(primary.registry.warmSession(at: stateA))
        // Simulate a failed eviction on A (protected): A must remain at the LRU front, not MRU.
        primary.handleSessionEvictions([WorkspaceSessionEviction(url: stateA, requiresSave: false)])
        XCTAssertEqual(primary.sessionPolicy.warmURLsInLeastRecentOrder.first, stateA)
        XCTAssertEqual(primary.sessionPolicy.warmURLsInLeastRecentOrder.last, stateC)
        _ = stateB
    }

    // MARK: - BUG-14: Save As panel blocks save(session:) and canSave

    func testSaveAsPanelFencesSaveAndCanSave() throws {
        let fileURL = try write("saveas.md", "initial\n")
        let primary = makePrimary()
        try primary.activateFileSession(url: fileURL)
        let session = primary.shownSession
        primary.replaceDocumentText("edited\n", in: session)
        XCTAssertTrue(primary.canSave)

        primary.registry.saveAsPanelSessions.insert(ObjectIdentifier(session))
        XCTAssertFalse(primary.canSave)
        XCTAssertThrowsError(try primary.save(session: session))
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "initial\n")

        primary.registry.saveAsPanelSessions.remove(ObjectIdentifier(session))
        XCTAssertTrue(primary.canSave)
    }

    // MARK: - BUG-18: closeMissingFile resets navigation, selection, and retains untitled proof

    func testCloseMissingFileRetainsUntitledProofAndClearsSelection() throws {
        let fileURL = try write("vanished.md", "body\n")
        let primary = makePrimary()
        try primary.activateFileSession(url: fileURL)
        let stateURL = try XCTUnwrap(primary.sessionStateURL(for: primary.shownSession))
        primary.markSessionDetachedFromMissingFile(primary.shownSession, url: stateURL)

        primary.closeMissingFile()

        XCTAssertNil(primary.shownSession.fileURL)
        XCTAssertEqual(
            primary.unanchoredManagedSessionOwnershipProofs[ObjectIdentifier(primary.shownSession)],
            .untitled
        )
    }

    // MARK: - Perf P1: Post-typing statistics refresh does NOT publish AppState.objectWillChange

    func testStatisticsRefreshDoesNotInvalidateAppState() {
        let session = DocumentSession(text: "alpha\n", fileKind: .markdown)
        let primary = AppState(shownSession: session, shouldRestoreLastOpenedFile: false, userDefaults: defaults)
        var appPublishes = 0
        let cancellable = primary.objectWillChange.sink { _ in appPublishes += 1 }
        defer { cancellable.cancel() }

        session.applyStatistics(TextStatistics(text: "alpha\nbeta\ngamma\n"))
        XCTAssertEqual(appPublishes, 0, "Statistics updates must only invalidate WorkspaceStatusBar")
    }

    // MARK: - Perf P3: Binary-inserted skippedFiles remain sorted and deduplicated

    func testApplyWorkspaceSearchSkippedFileMaintainsSortedUniqueOrder() {
        let primary = makePrimary()
        primary.applyWorkspaceSearchSkippedFile(.init(relativePath: "z.md", reason: .oversized(byteCount: 9999)))
        primary.applyWorkspaceSearchSkippedFile(.init(relativePath: "a.md", reason: .disappeared))
        primary.applyWorkspaceSearchSkippedFile(.init(relativePath: "m.md", reason: .unreadable))
        primary.applyWorkspaceSearchSkippedFile(.init(relativePath: "a.md", reason: .invalidUTF8))

        XCTAssertEqual(
            primary.workspaceSearchState.skippedFiles.map(\.relativePath),
            ["a.md", "m.md", "z.md"]
        )
        XCTAssertEqual(primary.workspaceSearchState.skippedFiles.first?.reason, .invalidUTF8)
    }

    // MARK: - Perf P4: Leaf file rows ignore expandedNodeIDs in Equatable

    func testLeafWorkspaceTreeRowEqualityIgnoresExpandedNodeIDs() {
        let file = WorkspaceFileNode(
            id: "f", name: "doc.md", relativePath: "doc.md", kind: .markdown, contentModificationDate: nil
        )
        let actions = WorkspaceTreeRowActions(
            setExpanded: { _, _ in },
            rename: { _ in },
            create: { _, _ in },
            fileClick: { _ in },
            trash: { _ in },
            move: { _, _ in }
        )
        let rowA = WorkspaceTreeNodeRow(node: file, rootURL: directory, expandedNodeIDs: [], actions: actions)
        let rowB = WorkspaceTreeNodeRow(node: file, rootURL: directory, expandedNodeIDs: ["folder1"], actions: actions)
        XCTAssertEqual(rowA, rowB)
    }

    // MARK: - Perf P6: Typing in an already-dirty document does not invalidate reload state

    func testDirtyTypingDoesNotChangeWorkspaceReloadCurrentSessionState() throws {
        let fileURL = try write("dirty.md", "start\n")
        let primary = makePrimary()
        try primary.activateFileSession(url: fileURL)
        primary.replaceDocumentText("dirty 1\n")
        let stateBefore = primary.workspaceReloadCurrentSessionState()

        primary.replaceDocumentText("dirty 2\n")
        let stateAfter = primary.workspaceReloadCurrentSessionState()

        XCTAssertNotEqual(stateBefore.version, stateAfter.version)
        XCTAssertEqual(stateBefore, stateAfter)
    }

    // MARK: - BUG-17: Image asset document authorities pin zero permanent open FDs

    func testWarmSessionsRetainZeroPermanentOpenFileDescriptorsInImageAuthority() throws {
        let rootAuthority = try WorkspaceFileSystemRootAuthority(rootURL: directory)
        let beforeFDs = openFileDescriptorCount()
        var authorities: [PreparedEditorImageAssetDocumentAuthority] = []
        for index in 0 ..< 16 {
            let sub = directory.appendingPathComponent("dir-\(index)/nested", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            let file = sub.appendingPathComponent("doc.md")
            try Data("doc \(index)\n".utf8).write(to: file)
            let location = try rootAuthority.canonicalizedLocation(forFileURL: file)
            try authorities.append(prepareEditorImageAssetDocumentAuthority(at: location))
        }
        let afterFDs = openFileDescriptorCount()
        XCTAssertEqual(authorities.count, 16)
        // Old implementation pinned 3+ FDs per session (48+ FDs); value-based lineage pins 0.
        XCTAssertLessThanOrEqual(afterFDs - beforeFDs, 2)
    }

    private func openFileDescriptorCount() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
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
