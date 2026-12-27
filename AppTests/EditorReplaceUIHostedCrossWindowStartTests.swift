import AppKit
@testable import EditorKit
import Foundation
import MarkdownCore
@testable import Plainsong
import XCTest

/// R6/R8. Every window of one registry shares one Replace authority generation. A press in
/// the new key window must survive a late event from the window that was pressed before it.
@MainActor
extension EditorFindHostedGateTests {
    func testHostedReplaceAllIgnoresOlderWindowsLateSelectionNotificationBeforeFirstTurn() async throws {
        try await assertReplaceAllSurvivesOlderPress(notifyingOlderWindow: true)
    }

    /// Control: the same two presses without the notification.
    func testHostedReplaceAllRunsAfterOlderWindowsPressBeforeFirstTurn() async throws {
        try await assertReplaceAllSurvivesOlderPress(notifyingOlderWindow: false)
    }

    func testHostedReplaceAllIgnoresPreparingWindowsLateSelectionNotification() async throws {
        let older = try await makeHostedReplaceRow()
        let newer = try await makeSiblingReplaceRow(beside: older)
        let olderButton = try await waitForBarButton(EditorFindAccessibility.replaceAllButton, in: older.window)
        let newerButton = try await waitForBarButton(EditorFindAccessibility.replaceAllButton, in: newer.window)
        let olderBefore = try EditorReplaceEffectSnapshot(older.appState, textView: hostedEditor(older))
        let newerBefore = try EditorReplaceEffectSnapshot(newer.appState, textView: hostedEditor(newer))
        let newerAction = newer.appState.editorFindHost.replaceBatch.actionID
        designateKeyWindow(older.window, in: older.group)
        let hold = try await startHeldBarReplaceAll(older) { try pressReplaceAll(olderButton) }
        let olderTask = try XCTUnwrap(older.appState.editorFindHost.replaceAllTask)
        let olderToken = try XCTUnwrap(older.appState.editorFindHost.replaceBatch.cancellation)

        XCTAssertFalse(olderToken.isCancelled)
        designateKeyWindow(newer.window, in: older.group)
        // The held worker keeps its selection observer until it drains.
        XCTAssertTrue(olderToken.isCancelled, "the key-window change alone stops the older worker")
        try pressReplaceAll(newerButton)
        let newerTask = try XCTUnwrap(newer.appState.editorFindHost.replaceAllTask)
        let generation = newer.appState.editorReplaceAuthorityGeneration
        try postDuplicateSelectionNotification(in: older)
        XCTAssertEqual(newer.appState.editorReplaceAuthorityGeneration, generation)

        await newerTask.value
        try assertReplacedOnce(newer, since: newerBefore, action: newerAction)
        hold.release()
        await olderTask.value
        XCTAssertEqual(older.appState.editorFindHost.replaceBatch.lastResult, .superseded)
        try assertHostedBatchDidNotWrite(older, since: olderBefore)
    }

    /// No suspension between the two presses and the notification: both tasks still wait for
    /// their first turn when it arrives.
    private func assertReplaceAllSurvivesOlderPress(
        notifyingOlderWindow: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let older = try await makeHostedReplaceRow()
        let newer = try await makeSiblingReplaceRow(beside: older)
        let olderButton = try await waitForBarButton(EditorFindAccessibility.replaceAllButton, in: older.window)
        let newerButton = try await waitForBarButton(EditorFindAccessibility.replaceAllButton, in: newer.window)
        let olderBefore = try EditorReplaceEffectSnapshot(older.appState, textView: hostedEditor(older))
        let newerBefore = try EditorReplaceEffectSnapshot(newer.appState, textView: hostedEditor(newer))
        let olderAction = older.appState.editorFindHost.replaceBatch.actionID
        let newerAction = newer.appState.editorFindHost.replaceBatch.actionID
        designateKeyWindow(older.window, in: older.group)

        try pressReplaceAll(olderButton, file: file, line: line)
        let olderTask = try XCTUnwrap(older.appState.editorFindHost.replaceAllTask, file: file, line: line)
        let olderGeneration = older.appState.editorReplaceAuthorityGeneration
        designateKeyWindow(newer.window, in: older.group)
        XCTAssertGreaterThan(
            newer.appState.editorReplaceAuthorityGeneration,
            olderGeneration,
            "the key-window change alone supersedes the older press",
            file: file,
            line: line
        )
        try pressReplaceAll(newerButton, file: file, line: line)
        let newerTask = try XCTUnwrap(newer.appState.editorFindHost.replaceAllTask, file: file, line: line)
        let generation = newer.appState.editorReplaceAuthorityGeneration
        if notifyingOlderWindow {
            try postDuplicateSelectionNotification(in: older, file: file, line: line)
        }
        XCTAssertEqual(newer.appState.editorReplaceAuthorityGeneration, generation, file: file, line: line)

        await olderTask.value
        await newerTask.value
        try assertReplacedOnce(newer, since: newerBefore, action: newerAction, file: file, line: line)
        try assertHostedBatchDidNotWrite(older, since: olderBefore, file: file, line: line)
        XCTAssertEqual(older.appState.editorFindHost.replaceBatch.actionID, olderAction, file: file, line: line)
        XCTAssertNil(older.appState.editorFindHost.replaceStatus, file: file, line: line)
    }

    /// Another window on `hosted`'s registry with its own `AppState`, document and expanded
    /// row, ready to press. It is left key.
    func makeSiblingReplaceRow(beside hosted: HostedReplaceWorkspace) async throws -> HostedReplaceWorkspace {
        let sibling = hosted.appState.makeSiblingFacade(admitsFileOperations: true)
        XCTAssertTrue(sibling.editorFindHost.replaceAuthority === hosted.appState.editorFindHost.replaceAuthority)
        let file = hosted.fixture.root.appendingPathComponent("other.md")
        try Data("hit three hit four".utf8).write(to: file)
        try sibling.open(url: file, rememberAsLastOpened: false, preserveWorkspace: true)
        sibling.setLayoutMode(.sourceOnly)
        let window = mountDesignatedKeyWorkspace(in: hosted.group, appState: sibling, originX: 40)
        addTeardownBlock { @MainActor in sibling.closeWorkspace() }
        designateKeyWindow(window, in: hosted.group)
        try await waitUntil("the sibling editor installs and applies its initial styling", timeout: 20) {
            self.editorCoordinator(in: window)?.lastAppliedHighlightRevision != nil
                && self.editorTextView(in: window)?.text == sibling.shownSession.text
        }
        let row = HostedReplaceWorkspace(
            fixture: WorkspaceFixture(
                root: hosted.fixture.root,
                appState: sibling,
                defaults: hosted.fixture.defaults,
                defaultsSuiteName: hosted.fixture.defaultsSuiteName
            ),
            group: hosted.group,
            window: window
        )
        XCTAssertTrue(try window.makeFirstResponder(hostedEditor(row)))
        openFindBar(sibling, query: "hit")
        sibling.setEditorReplaceExpanded(true)
        try await focusEditorOnCurrentMatch(row, window: window)
        try await waitForHostedReplaceObservationQuiescence(row)
        installProductionKeyWindowSeams(sibling, group: hosted.group)
        _ = try await waitForReplacementField(in: window)
        try typeReplacement("NEW", in: window)
        return row
    }

    /// STTextView can repeat its notification for a selection that did not change.
    func postDuplicateSelectionNotification(
        in hosted: HostedReplaceWorkspace,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let editor = try hostedEditor(hosted)
        let selection = editor.selectedRange()
        NotificationCenter.default.post(name: MarkdownSTTextView.didChangeSelectionNotification, object: editor)
        XCTAssertEqual(editor.selectedRange(), selection, file: file, line: line)
    }

    func assertReplacedOnce(
        _ hosted: HostedReplaceWorkspace,
        since before: EditorReplaceEffectSnapshot,
        action: UInt64,
        text: String = "NEW three NEW four",
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let app = hosted.appState
        XCTAssertEqual(app.shownSession.text, text, file: file, line: line)
        XCTAssertEqual(app.shownSession.version, before.appVersion + 1, file: file, line: line)
        XCTAssertEqual(app.editorFindHost.replaceBatch.actionID, action + 1, file: file, line: line)
        let editor = try hostedEditor(hosted)
        editor.undoManager?.undo()
        XCTAssertEqual(app.shownSession.text, before.appText, file: file, line: line)
        XCTAssertFalse(editor.undoManager?.canUndo == true, file: file, line: line)
    }
}
