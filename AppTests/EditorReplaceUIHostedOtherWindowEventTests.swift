import AppKit
@testable import EditorKit
import Foundation
import MarkdownCore
@testable import Plainsong
import SwiftUI
import WorkspaceKit
import XCTest

/// R7/R8 and `docs/window-state-gates.md` §3.2. Late work of an older window, or of its
/// document, must not drop a Replace All pressed in the new key window. The same events
/// about the pressed window or its document still drop it.
@MainActor
extension EditorFindHostedGateTests {
    /// No suspension from the press to the last event: the task still waits for its first turn.
    func testHostedReplaceAllBeforeFirstTurnSurvivesAnotherWindowsEvents() async throws {
        let (older, newer) = try await makeReplaceRowPair()
        let olderSession = older.appState.shownSession
        let first = try firstFileLocation(in: older)
        let button = try await waitForBarButton(EditorFindAccessibility.replaceAllButton, in: newer.window)
        let before = try EditorReplaceEffectSnapshot(newer.appState, textView: hostedEditor(newer))
        let action = newer.appState.editorFindHost.replaceBatch.actionID

        try pressReplaceAll(button)
        let task = try XCTUnwrap(newer.appState.editorFindHost.replaceAllTask)
        let generation = newer.appState.editorReplaceAuthorityGeneration
        try setAndClearFences(on: older.appState, about: olderSession)
        assertGeneration(generation, in: newer, after: "a fence set and cleared for the older document")
        try older.appState.activateAnchoredFileSession(at: first)
        older.window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(older.appState.shownSession === olderSession)
        assertGeneration(generation, in: newer, after: "a file opened in the older window")
        try tearDownContent(of: older)
        assertGeneration(generation, in: newer, after: "the older window's content torn down")

        XCTAssertEqual(newer.appState.editorFindHost.replaceBatch.actionID, action, "the worker has not started")
        await task.value
        try assertReplacedOnce(newer, since: before, action: action)
    }

    func testHostedPreparingReplaceAllSurvivesAnotherWindowsLateFolderScan() async throws {
        try await assertPreparingReplaceAllSurvives { older in
            let app = older.appState
            let session = app.shownSession
            _ = try self.firstFileLocation(in: older)
            try app.scheduleWorkspaceReload(
                root: XCTUnwrap(app.workspaceRootURL),
                selectFirstIfNeeded: true,
                errorTitle: "Could Not Open Workspace"
            )
            await app.workspaceReloadTask?.value
            XCTAssertEqual(app.shownSession.text, "first file")
            try await self.waitUntil("the older window's editor rebinds to the opened file") {
                app.liveEditorDocumentBindingInstallations(for: session).isEmpty
                    && app.liveEditorDocumentBindingInstallations(for: app.shownSession).count == 1
                    && self.editorTextView(in: older.window)?.text == app.shownSession.text
            }
        }
    }

    func testHostedPreparingReplaceAllSurvivesAnotherWindowsFencesInspectionAndSave() async throws {
        try await assertPreparingReplaceAllSurvives { older in
            let app = older.appState
            let session = app.shownSession
            try self.setAndClearFences(on: app, about: session)
            app.handleExternalChange(for: session)
            XCTAssertNotNil(app.externalDiskInspectionTasks[ObjectIdentifier(session)])
            try await self.waitForHostedReplaceObservationQuiescence(older)
            app.replaceDocumentText("hit one hit two, edited")
            try app.saveCurrentDocument()
            XCTAssertFalse(session.isDirty)
        }
    }

    func testHostedPreparingReplaceAllSurvivesAnotherWindowsTeardown() async throws {
        try await assertPreparingReplaceAllSurvives { older in
            older.appState.closeEditorFindBar()
            try await self.waitUntil("the older window's bar unmounts") {
                self.findQueryField(in: older.window) == nil
            }
            try self.tearDownContent(of: older)
        }
    }

    /// Controls: events about the pressed window or its document, whichever window raises them.
    func testHostedPreparingReplaceAllDropsOnEventsAboutItsOwnWindowOrDocument() async throws {
        let (older, newer) = try await makeReplaceRowPair()
        let app = newer.appState
        let session = app.shownSession
        let url = try XCTUnwrap(app.sessionStateURL(for: session))
        try await assertPreparingReplaceAllDropped(newer, by: "a fence raised through the older window") {
            try self.setAndClearFences(on: older.appState, about: session)
        }
        try await assertPreparingReplaceAllDropped(newer, by: "a fence on its URL") {
            app.registry.detachedSessionURLs.insert(url)
            app.registry.detachedSessionURLs.remove(url)
        }
        try await assertPreparingReplaceAllDropped(newer, by: "a disk inspection from the older window") {
            older.appState.handleExternalChange(for: session)
            try await self.waitForHostedReplaceObservationQuiescence(newer)
        }
        try await assertPreparingReplaceAllDropped(newer, by: "a Reload or Keep Mine completed elsewhere") {
            older.appState.editorReplaceExternalResolutionDidComplete(for: session)
        }
        try await assertPreparingReplaceAllDropped(newer, by: "a key-window round trip") {
            self.designateKeyWindow(older.window, in: older.group)
            self.designateKeyWindow(newer.window, in: older.group)
        }
        try await assertPreparingReplaceAllDropped(newer, by: "its editor installation revoked and restored") {
            let installation = try XCTUnwrap(self.editorCoordinator(in: newer.window)?
                .currentDocumentBindingInstallation)
            let binding = app.editorDocumentBinding(for: session)
            binding.onLifecycle(.revoked(installation))
            binding.onLifecycle(.installed(installation))
        }
        try await assertPreparingReplaceAllDropped(newer, by: "a file opened in its own window") {
            try app.open(
                url: self.firstFileLocation(in: older).fileURL,
                rememberAsLastOpened: false,
                preserveWorkspace: true
            )
            XCTAssertFalse(app.shownSession === session)
        }
    }

    // MARK: - Support

    /// The older window was key and ready to press before the newer one, which is left key.
    private func makeReplaceRowPair() async throws -> (older: HostedReplaceWorkspace, newer: HostedReplaceWorkspace) {
        let older = try await makeHostedReplaceRow()
        let newer = try await makeSiblingReplaceRow(beside: older)
        return (older, newer)
    }

    private func assertPreparingReplaceAllSurvives(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ event: @MainActor (HostedReplaceWorkspace) async throws -> Void
    ) async throws {
        let (older, newer) = try await makeReplaceRowPair()
        let host = newer.appState.editorFindHost
        let button = try await waitForBarButton(EditorFindAccessibility.replaceAllButton, in: newer.window)
        let before = try EditorReplaceEffectSnapshot(newer.appState, textView: hostedEditor(newer))
        let action = host.replaceBatch.actionID
        let hold = try await startHeldBarReplaceAll(newer) { try pressReplaceAll(button) }
        let task = try XCTUnwrap(host.replaceAllTask)
        let generation = newer.appState.editorReplaceAuthorityGeneration
        try await event(older)
        assertGeneration(generation, in: newer, after: "the older window's event", file: file, line: line)
        XCTAssertTrue(host.replaceBatch.isPreparing, file: file, line: line)
        hold.release()
        await task.value
        try assertReplacedOnce(newer, since: before, action: action, file: file, line: line)
    }

    private func assertPreparingReplaceAllDropped(
        _ hosted: HostedReplaceWorkspace,
        by reason: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ event: @MainActor () async throws -> Void
    ) async throws {
        let host = hosted.appState.editorFindHost
        let session = hosted.appState.shownSession
        let button = try await waitForBarButton(EditorFindAccessibility.replaceAllButton, in: hosted.window)
        let hold = try await startHeldBarReplaceAll(hosted) { try pressReplaceAll(button) }
        let task = try XCTUnwrap(host.replaceAllTask)
        let (text, version) = (session.text, session.version)
        host.replaceBatch.lastResult = nil
        try await event()
        XCTAssertFalse(host.replaceBatch.isPreparing, reason, file: file, line: line)
        hold.release()
        await task.value
        XCTAssertEqual(host.replaceBatch.lastResult, .superseded, reason, file: file, line: line)
        XCTAssertEqual(session.text, text, reason, file: file, line: line)
        XCTAssertEqual(session.version, version, reason, file: file, line: line)
    }

    private func assertGeneration(
        _ generation: UInt64,
        in hosted: HostedReplaceWorkspace,
        after event: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(
            hosted.appState.editorReplaceAuthorityGeneration,
            generation,
            event + replaceBarTraceDiagnostic(hosted.appState),
            file: file,
            line: line
        )
    }

    /// Adds the file a scan of the window's folder opens first.
    private func firstFileLocation(in hosted: HostedReplaceWorkspace) throws -> WorkspaceFileSystemLocation {
        try Data("first file".utf8).write(to: hosted.fixture.root.appendingPathComponent("a-first.md"))
        return try XCTUnwrap(hosted.appState.workspaceSearchRootAuthority).location(relativePath: "a-first.md")
    }

    /// One session-keyed and one URL-keyed fence.
    private func setAndClearFences(on app: AppState, about session: DocumentSession) throws {
        try app.beginWorkspaceNamespaceMutation([session])
        app.endWorkspaceNamespaceMutation([session])
        let url = try XCTUnwrap(app.sessionStateURL(for: session))
        app.pendingExternalTexts[url] = "disk"
        app.pendingExternalTexts[url] = nil
        XCTAssertNil(app.pendingExternalTexts[url])
    }

    /// SwiftUI unmounts the window's bar, replacement row and editor in this call. On macOS 15 a
    /// document switch can reach the editor on a later run-loop turn, so the editor may still be
    /// bound to the previous document here.
    private func tearDownContent(of hosted: HostedReplaceWorkspace) throws {
        let registry = hosted.appState.registry
        let installation = try XCTUnwrap(editorCoordinator(in: hosted.window)?.currentDocumentBindingInstallation)
        XCTAssertNotNil(registry.editorBindingInstallations[installation])
        let others = registry.editorBindingInstallations.count - 1
        let member = try XCTUnwrap(hosted.group.members.first { $0.window === hosted.window })
        member.host.hostingView.rootView = AnyView(EmptyView())
        member.host.hostingView.layoutSubtreeIfNeeded()
        XCTAssertNil(registry.editorBindingInstallations[installation])
        XCTAssertEqual(registry.editorBindingInstallations.count, others)
    }
}
