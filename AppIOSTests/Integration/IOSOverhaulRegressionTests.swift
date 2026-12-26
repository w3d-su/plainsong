import EditorKitIOS
import Foundation
import MarkdownCore
@testable import PlainsongIOS
import UIKit
import WorkspaceCore
import WorkspaceKitIOS
import XCTest

@MainActor
final class IOSOverhaulRegressionTests: XCTestCase {
    // APP1: Ordered observer delivery in IOSDocumentSceneController
    func testSceneControllerNotifiesObserversInRegistrationOrder() {
        let fixture = IOSSceneControllerFixture()
        var order: [Int] = []
        let o1 = fixture.controller.observe { _ in order.append(1) }
        let o2 = fixture.controller.observe { _ in order.append(2) }
        let o3 = fixture.controller.observe { _ in order.append(3) }
        defer { o1.cancel(); o2.cancel(); o3.cancel() }
        order.removeAll()

        fixture.controller.publish()
        XCTAssertEqual(order, [1, 2, 3])
    }

    // APP3: Background flush cancels task on expiration and stays single-flight
    func testBackgroundFlushCancelsOnExpirationAndIsSingleFlight() async {
        let facade = FakeSceneFacade(
            capabilities: IOSSceneCapabilities(
                editor: nil, documents: nil, workspace: nil, preview: nil, assets: nil
            )
        )
        let scene = IOSShellSceneState(facade: facade)
        var expireHandler: (@MainActor @Sendable () -> Void)?
        var ended = 0
        let assertion = IOSBackgroundFlushAssertion(
            acquire: { handler in
                expireHandler = handler
                return UIBackgroundTaskIdentifier(rawValue: 42)
            },
            release: { _ in ended += 1 }
        )
        let first = scene.flushForBackground(assertion: assertion)
        let second = scene.flushForBackground(assertion: assertion)
        expireHandler?()
        await first.value
        await second.value
        XCTAssertEqual(ended, 1)
        XCTAssertEqual(facade.flushCount, 1)
    }

    // APP4: Read-only find shortcuts work when editorCanWrite == false
    func testReadOnlyFindActionsStayEnabledWhenEditorCannotWrite() {
        let editor = FakeEditorBinding()
        editor.canWrite = false
        let provider = IOSAuthoringController()
        let stored = ShellFixtures.storedDocument(state: .ready(canWrite: false, accessGeneration: 1))
        let facade = FakeSceneFacade(
            snapshot: ShellFixtures.sceneSnapshot(document: stored),
            capabilities: IOSSceneCapabilities(
                editor: editor, documents: nil, workspace: nil, preview: nil, assets: nil
            )
        )
        let scene = IOSShellSceneState(facade: facade, surfaces: IOSShellFeatureSurfaces(authoring: provider))
        scene.startObserving()
        defer { scene.stopObserving() }
        let router = scene.actionRouter

        XCTAssertFalse(scene.chrome.editorCanWrite)
        XCTAssertTrue(router.isEnabled(.nextMatch))
        XCTAssertTrue(router.isEnabled(.previousMatch))
        XCTAssertTrue(router.isEnabled(.useSelectionForFind))
        XCTAssertFalse(router.isEnabled(.bold))
        XCTAssertEqual(router.perform(.nextMatch), .performed)
        XCTAssertEqual(router.perform(.bold), .disabled)
    }

    // APP5: Cross-file workspace search keeps sheet presented when reveal fails
    func testCrossFileWorkspaceSearchKeepsSheetOpenWhenRevealFails() async {
        let first = ShellFixtures.storedDocument(text: "first", path: "a.md")
        let second = ShellFixtures.storedDocument(text: "needle here", path: "b.md")
        let editor = FakeEditorBinding(text: "needle here", identity: second.revision.documentID)
        editor.revealResult = false
        let workspace = ShellFixtures.workspace(entries: [
            ShellFixtures.entry("a.md"), ShellFixtures.entry("b.md"),
        ])
        let facade = FakeSceneFacade(
            snapshot: ShellFixtures.sceneSnapshot(document: first, workspace: workspace),
            capabilities: IOSSceneCapabilities(
                editor: editor, documents: nil, workspace: nil, preview: nil, assets: nil
            )
        )
        facade.onOpen = { [weak facade] (url: URL, _: IOSWorkspaceScope) in
            guard let facade, url.lastPathComponent == "b.md" else { return }
            facade.emit(ShellFixtures.sceneSnapshot(document: second, workspace: workspace))
        }
        let scene = IOSShellSceneState(facade: facade)
        scene.startObserving()
        defer { scene.stopObserving() }
        scene.present(.workspaceSearch)
        let hit = IOSWorkspaceSearchHit(
            id: "0", range: NSRange(location: 0, length: 6), line: 1,
            preview: "needle here", previewMatchRange: NSRange(location: 0, length: 6),
            matchedText: "needle"
        )
        let section = IOSWorkspaceSearchSection(
            id: "b.md", relativePath: "b.md", location: second.location, hits: [hit], truncated: false
        )
        scene.openWorkspaceSearchHit(hit, in: section)
        await scene.workspaceSearchActivation?.value
        XCTAssertEqual(scene.presentation, IOSShellPresentation.workspaceSearch)
        XCTAssertEqual(scene.workspaceSearch.statusText, "The match could not be selected.")
    }

    // APP8: Recovery discard removes draft and refreshes list
    func testRecoveryDiscardRemovesDraftAndRefreshesList() async {
        let record = IOSRecoveryRecord(
            recordID: UUID(), operationID: UUID(), documentID: UUID(),
            revisionVersion: 3, workspaceID: UUID(), accessGeneration: 1,
            resourceID: nil, relativePathUTF8: Data("note.md".utf8),
            fileURLPath: "/tmp/note.md", source: "draft", baseline: "base",
            reason: .backgroundDeadline
        )
        var stored = [record]
        let fixture = IOSSceneControllerFixture()
        let controller = IOSRecoveryController(
            list: { IOSRecoveryList(records: stored, corruptNames: []) },
            load: { _ in record },
            capture: fixture.controller.captureRecoveryRestore,
            restore: { _, _, _ in },
            discard: { target in stored.removeAll { $0.recordID == target.recordID } }
        )
        XCTAssertTrue(controller.canDiscard)
        await controller.refresh()
        await controller.select(record.recordID)
        await controller.discard(record)
        XCTAssertNil(controller.detail)
        XCTAssertTrue(controller.records.isEmpty)
    }

    // APP9: Pre-session opening/unavailable state projects into chrome
    func testChromeProjectsPreSessionOpeningAndUnavailableStates() {
        let opening = IOSAppSceneSnapshot(
            document: nil, documentState: .opening(accessGeneration: 1), workspace: nil, unavailableReason: nil
        )
        let openingChrome = IOSShellChromeSnapshot(scene: opening, editor: nil)
        XCTAssertEqual(openingChrome.status, .opening)
        XCTAssertTrue(openingChrome.hasDocument)

        let unavail = IOSAppSceneSnapshot(
            document: nil, documentState: .unavailable(accessGeneration: 1, reason: .access(.offline)),
            workspace: nil, unavailableReason: nil
        )
        let unavailChrome = IOSShellChromeSnapshot(scene: unavail, editor: nil)
        XCTAssertEqual(unavailChrome.status, .unavailable)
        XCTAssertTrue(unavailChrome.hasDocument)
    }

    // APP10: First Find Next after query reveals match 1 instead of skipping to match 2
    func testFirstFindNextRevealsFirstMatchInsteadOfSkippingToSecond() {
        let h = AuthoringHarness(text: "foo bar foo baz")
        h.controller.setFindQuery("foo", using: h.editor)
        h.scheduler.finishLatest()
        XCTAssertEqual(h.editor.revealCalls.count, 0)
        h.controller.perform(.nextMatch, using: h.editor)
        XCTAssertEqual(h.controller.find.session?.currentOrdinal, 1)
        XCTAssertEqual(h.editor.revealCalls.last?.range, NSRange(location: 0, length: 3))
        h.controller.perform(.nextMatch, using: h.editor)
        XCTAssertEqual(h.controller.find.session?.currentOrdinal, 2)
        XCTAssertEqual(h.editor.revealCalls.last?.range, NSRange(location: 8, length: 3))
    }

    // APP12: Failed openPickedURL preserves previous workspace grant
    func testFailedOpenPickedURLPreservesCurrentWorkspace() async throws {
        let fixture = IOSSceneControllerFixture()
        let folder = URL(fileURLWithPath: "/synthetic/keep", isDirectory: true)
        try await fixture.controller.openPickedURL(folder, scope: .directory)
        let keptGrant = try XCTUnwrap(fixture.controller.currentGrant)

        fixture.workspace.singleFileKind = .image
        do {
            try await fixture.controller.openPickedURL(
                URL(fileURLWithPath: "/synthetic/bad.png"), scope: .singleFile
            )
            XCTFail("Expected unsupportedType")
        } catch let failure as IOSDocumentFailure {
            XCTAssertEqual(failure, .access(.unsupportedType))
        }
        XCTAssertEqual(fixture.controller.currentGrant?.workspaceID, keptGrant.workspaceID)
        XCTAssertTrue(fixture.controller.grantIsCurrent)
        XCTAssertNotNil(fixture.controller.snapshot.workspace)
    }

    // APP17: Nested document-screen mounts keep focus across size-class transitions
    func testSizeClassTransitionDoesNotDropCommandFocus() {
        let editor = FakeEditorBinding()
        let facade = FakeSceneFacade(
            snapshot: ShellFixtures.sceneSnapshot(document: ShellFixtures.storedDocument()),
            capabilities: IOSSceneCapabilities(
                editor: editor, documents: nil, workspace: nil, preview: nil, assets: nil
            )
        )
        let scene = IOSShellSceneState(facade: facade)
        scene.startObserving()
        defer { scene.stopObserving() }

        scene.documentScreenDidAppear()
        scene.documentScreenDidAppear()
        scene.documentScreenDidDisappear()
        XCTAssertEqual(facade.setCommandFocusCalls.last?.focused, true)
        scene.documentScreenDidDisappear()
        XCTAssertEqual(facade.setCommandFocusCalls.last?.focused, false)
    }

    // APP21: Byte-exact parentDirectoryLocation preserves NFD and repeated slashes
    func testParentDirectoryLocationSlicesExactUTF8Bytes() {
        let nfd = "cafe\u{0301}/sub/note.md"
        let loc = IOSFileLocation(
            workspaceID: IOSWorkspaceIdentity(rawValue: UUID()),
            accessGeneration: 1,
            relativePath: nfd,
            fileURL: URL(fileURLWithPath: "/tmp/\(nfd)"),
            resourceID: nil
        )
        let parent = loc.parentDirectoryLocation
        XCTAssertEqual(parent?.relativePath.utf8.map { $0 }, Array("cafe\u{0301}/sub".utf8))
    }

    // APP26: SVG sniff succeeds even when multi-byte UTF-8 spans byte 512
    func testSVGSniffHandlesSplitMultibyteAtByte512() {
        var bytes = Data("<svg>".utf8)
        bytes.append(contentsOf: repeatElement(UInt8(ascii: " "), count: 506))
        bytes.append(contentsOf: "繁".utf8) // 3-byte UTF-8 spans bytes 511..513
        bytes.append(contentsOf: "</svg>".utf8)
        XCTAssertEqual(IOSImageByteSignature.sniff(bytes), .svg)
    }

    // P1: Workspace projection fast path matches identical requestID
    func testWorkspaceProjectionFastPathMatchesIdenticalRequestID() {
        let snapshot = ShellFixtures.workspace(entries: [ShellFixtures.entry("a.md")])
        XCTAssertTrue(IOSShellWorkspaceProjection.matches(snapshot, snapshot))
    }

    // P2: Read cache LRU eviction retains recently used entries and bounds memory
    func testSearchReadCacheEvictsLeastRecentlyUsedEntries() {
        var cache = IOSWorkspaceSearchReadCache()
        let ws = IOSWorkspaceIdentity(rawValue: UUID())
        let chunk = String(repeating: "a", count: 12 * 1024 * 1024)
        let loc1 = IOSFileLocation(
            workspaceID: ws, accessGeneration: 1, relativePath: "1.md",
            fileURL: URL(fileURLWithPath: "/tmp/1.md"), resourceID: nil
        )
        let loc2 = IOSFileLocation(
            workspaceID: ws, accessGeneration: 1, relativePath: "2.md",
            fileURL: URL(fileURLWithPath: "/tmp/2.md"), resourceID: nil
        )
        let loc3 = IOSFileLocation(
            workspaceID: ws, accessGeneration: 1, relativePath: "3.md",
            fileURL: URL(fileURLWithPath: "/tmp/3.md"), resourceID: nil
        )
        cache.store(.text(chunk), for: loc1)
        cache.store(.text(chunk), for: loc2)
        // Touch loc1 so loc2 becomes LRU
        XCTAssertNotNil(cache.load(loc1))
        cache.store(.text(chunk), for: loc3)
        XCTAssertNotNil(cache.load(loc1))
        XCTAssertNil(cache.load(loc2))
        XCTAssertNotNil(cache.load(loc3))
    }

    // APP16: Export clears file bytes on presentation finish
    func testExporterClearsFileDataAfterFinishPresentation() {
        let exporter = IOSDocumentExportController()
        exporter.file = IOSExportedFileDocument(data: Data("hello".utf8))
        exporter.finishPresentation(.success(URL(fileURLWithPath: "/tmp/out.html")))
        XCTAssertNil(exporter.file)
    }

    // APP25: Performance frame clock removes run-loop observer on stop()
    func testPerformanceFrameClockStopResumesPendingAfterCommit() async {
        let clock = IOSPerformanceFrameClock(screen: nil)
        let task = Task { await clock.afterCommit() }
        clock.stop()
        let time = await task.value
        XCTAssertGreaterThan(time, 0)
    }
}
