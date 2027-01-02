import AppKit
@testable import EditorKit
import Foundation
import MarkdownCore
@testable import Plainsong
import XCTest

/// R4/R6/R7/R8. Deliver the real command and the superseding event in one synchronous
/// main-actor turn. Waiting for a preparation checkpoint would miss this interval.
@MainActor
extension EditorFindHostedGateTests {
    func testHostedReplaceAllRefusesWriteFenceAtPressEvenWhenClearedBeforeFirstTurn() async throws {
        let hosted = try await makeHostedReplaceRow()
        let app = hosted.appState
        let button = try await waitForBarButton(EditorFindAccessibility.replaceAllButton, in: hosted.window)
        let editor = try hostedEditor(hosted)
        let before = EditorReplaceEffectSnapshot(app, textView: editor)
        let action = app.editorFindHost.replaceBatch.actionID
        let session = app.shownSession

        do {
            try app.beginWorkspaceNamespaceMutation([session])
            defer { app.endWorkspaceNamespaceMutation([session]) }
            XCTAssertEqual(app.editorReplaceAuthorizationDecision(for: session), .refused(.workspaceMutationWriteFence))
            try pressReplaceAll(button)
            XCTAssertEqual(app.editorFindHost.replaceStatus?.blockedReason, .workspaceMutationWriteFence)
            XCTAssertNil(app.editorFindHost.replaceAllTask, "a refused press queues no work")
        }
        XCTAssertEqual(app.editorReplaceAuthorizationDecision(for: session), .allowed)

        await awaitBarReplaceAll(app)
        try await waitUntil("clearing the fence withdraws the refusal") { app.editorFindHost.replaceStatus == nil }
        try assertReplaceAllDidNotStart(hosted, since: before, action: action)
        XCTAssertEqual(editor.selectedRange(), before.selection)
        XCTAssertEqual(app.editorFindHost.controller.session, before.findSession)

        // Positive control on the same installation and match set.
        XCTAssertTrue(EditorFindCommandDelivery.performReplaceAll())
        await awaitBarReplaceAll(app)
        XCTAssertEqual(session.text, "NEW one NEW two")
        XCTAssertEqual(session.version, before.appVersion + 1)
        editor.undoManager?.undo()
        XCTAssertEqual(session.text, before.appText)
        XCTAssertFalse(editor.undoManager?.canUndo == true)
    }

    func testHostedSmallReplaceAllShowsApplying() async throws {
        let hosted = try await makeHostedReplaceRow()
        let app = hosted.appState
        let state = app.editorFindHost.replaceBatch
        let publish = try XCTUnwrap(state.onPresentationChange)
        var activities: [EditorReplaceActivity] = []
        state.onPresentationChange = { [weak state] in
            if let state { activities.append(state.activity) }
            publish()
        }

        XCTAssertTrue(EditorFindCommandDelivery.performReplaceAll())
        await awaitBarReplaceAll(app)

        XCTAssertTrue(activities.contains(.applying), "\(activities)")
        XCTAssertEqual(app.shownSession.text, "NEW one NEW two")
    }

    /// A new plan waits for the earlier worker to stop. The earlier action's end is not its end.
    func testHostedEarlierReplaceAllEndingLeavesTheWaitingPlanCancellable() async throws {
        let hosted = try await makeHostedReplaceRow(source: String(repeating: "hit ", count: 200))
        let app = hosted.appState
        let state = app.editorFindHost.replaceBatch
        let hold = try await startHeldBarReplaceAll(hosted) {
            XCTAssertTrue(EditorFindCommandDelivery.performReplaceAll())
        }
        let earlier = state.actionID
        XCTAssertTrue(EditorFindCommandDelivery.performReplaceAll())
        try await waitUntil("the second plan waits for the first worker") {
            state.actionID > earlier && state.isPreparing
        }

        state.finish(action: earlier, result: .superseded)

        XCTAssertTrue(state.isPreparing, "the waiting plan still shows its progress")
        XCTAssertNotNil(state.cancellation, "Cancel still reaches the waiting plan")
        app.cancelEditorReplaceAll()
        hold.release()
        await awaitBarReplaceAll(app)
        XCTAssertEqual(state.lastResult, .cancelled)
        XCTAssertEqual(app.shownSession.text, String(repeating: "hit ", count: 200))
    }

    func testHostedReplaceAllMenuRefusesCompositionEndingBeforeFirstTurn() async throws {
        let hosted = try await makeHostedReplaceRow()
        let app = hosted.appState
        let field = try XCTUnwrap(try beginComposition(in: .replacementField, of: hosted))
        let before = try EditorReplaceEffectSnapshot(app, textView: hostedEditor(hosted))
        let action = app.editorFindHost.replaceBatch.actionID

        XCTAssertTrue(EditorFindCommandDelivery.performReplaceAll())
        XCTAssertEqual(app.editorFindHost.replaceStatus?.text, EditorReplaceStatusText.markedText)
        XCTAssertNil(app.editorFindHost.replaceAllTask)
        field.unmarkText()
        XCTAssertFalse(field.hasMarkedText())

        await awaitBarReplaceAll(app)
        try assertReplaceAllDidNotStart(hosted, since: before, action: action)
    }

    func testHostedReplaceAllButtonDropsWorkspaceSearchBeforeFirstTurn() async throws {
        let hosted = try await makeHostedReplaceRow()
        let app = hosted.appState
        let request = app.workspaceSearchUI.focusRequestID
        try await assertReplaceAllDropped(hosted, via: .button) {
            XCTAssertTrue(PlainsongWorkspaceSearchKeyAction.performIfAvailable())
            XCTAssertEqual(app.workspaceSearchUI.focusRequestID, request + 1)
            XCTAssertTrue(app.editorFindHost.ui.isReplaceRowActive)
        }

        // The second shortcut returns to Files without requesting Search focus again.
        try await waitUntil("the Search sidebar is visible before the second shortcut") {
            app.workspaceSearchUI.mode == .search && !app.isWorkspaceSidebarHiddenInKeyWindow
                && app.workspaceSearchUI.focusAppliedID == request + 1
        }
        try await assertReplaceAllDropped(hosted, via: .button) {
            XCTAssertTrue(PlainsongWorkspaceSearchKeyAction.performIfAvailable())
            XCTAssertEqual(app.workspaceSearchUI.mode, .files)
            XCTAssertEqual(app.workspaceSearchUI.focusRequestID, request + 1)
        }
    }

    func testHostedReplaceAllMenuDropsFindRefocusBeforeFirstTurn() async throws {
        let hosted = try await makeHostedReplaceRow()
        let host = hosted.appState.editorFindHost
        let request = host.ui.focusRequestID
        try await assertReplaceAllDropped(hosted, via: .menu) {
            XCTAssertTrue(EditorFindCommandDelivery.performShowFind())
            XCTAssertEqual(host.ui.focusRequestID, request + 1)
            XCTAssertTrue(host.ui.isReplaceRowActive)
        }
        try await waitUntil("the new Find request keeps its own focus receipt") {
            host.ui.focusAppliedID == request + 1 && self.isFindFieldFirstResponder(in: hosted.window)
        }
    }

    func testHostedReplaceAllMenuLosingResponderBeforeFirstTurnStartsNoWorker() async throws {
        let hosted = try await makeHostedReplaceRow()
        try await assertReplaceAllDropped(hosted, via: .menu) {
            XCTAssertTrue(hosted.window.makeFirstResponder(nil))
            XCTAssertFalse(hosted.appState.isEditorReplaceMenuCommandEligible())
        }
    }

    func testHostedReplaceAllDropsChangedQueryGenerationBeforeFirstTurn() async throws {
        let hosted = try await makeHostedReplaceRow()
        let controller = hosted.appState.editorFindHost.controller
        let session = try XCTUnwrap(controller.session)
        let generation = controller.queryGeneration
        // A generation can advance even with the same retained session and visible query.
        try await assertReplaceAllDropped(hosted, via: .menu) {
            controller.cancelInFlightWork()
            XCTAssertGreaterThan(controller.queryGeneration, generation)
            XCTAssertEqual(controller.session, session)
        }
    }

    func testHostedReplaceAllDropsQueryRoundTripBeforeFirstTurnWithoutPublishingARefusal() async throws {
        let hosted = try await makeHostedReplaceRow()
        let app = hosted.appState
        let controller = app.editorFindHost.controller
        let hold = EditorFindMatchHold()
        controller.testMatchHold = hold
        defer {
            hold.release()
            controller.testMatchHold = nil
        }
        try await assertReplaceAllDropped(hosted, via: .button) {
            app.handleEditorFindQueryTextChange("one")
            app.handleEditorFindQueryTextChange("hit")
            XCTAssertNil(controller.session)
        }

        // A new press while the very same query is recomputing must refuse immediately.
        XCTAssertTrue(EditorFindCommandDelivery.performReplaceAll())
        XCTAssertEqual(app.editorFindHost.replaceStatus?.text, "The search is updating; try again")
        XCTAssertNil(app.editorFindHost.replaceAllTask)
        hold.release()
        await awaitBarReplaceAll(app)
        try await waitUntil("only Find resumes after the held query returns") { controller.session?.total == 2 }
        XCTAssertEqual(app.shownSession.text, "hit one hit two")
        XCTAssertEqual(controller.replacementScheduleCount, 0)
        XCTAssertFalse(try hostedEditor(hosted).undoManager?.canUndo == true)
    }

    func testHostedReplaceAllDropsAnEditedRevisionBeforeFirstTurn() async throws {
        let hosted = try await makeHostedReplaceRow()
        let app = hosted.appState
        let editor = try hostedEditor(hosted)
        let button = try await waitForBarButton(EditorFindAccessibility.replaceAllButton, in: hosted.window)
        XCTAssertTrue(hosted.window.makeFirstResponder(editor))
        editor.textSelection = NSRange(location: app.shownSession.text.utf16.count, length: 0)
        let action = app.editorFindHost.replaceBatch.actionID
        let revision = app.shownSession.version
        try pressReplaceAll(button)
        let task = try XCTUnwrap(app.editorFindHost.replaceAllTask)
        editor.insertText("!", replacementRange: editor.selectedRange())
        XCTAssertEqual(app.shownSession.version, revision + 1)
        XCTAssertEqual(app.shownSession.text, "hit one hit two!")
        let edited = EditorReplaceEffectSnapshot(app, textView: editor)
        await task.value
        try await waitUntil("Find counts the edited revision") {
            app.editorFindHost.controller.session?.total == 2
                && app.editorFindHost.controller.documentBinding.revision == UInt64(revision + 1)
        }
        try assertReplaceAllDidNotStart(hosted, since: edited, action: action)
        XCTAssertNil(app.editorFindHost.replaceStatus)
        editor.undoManager?.undo()
        XCTAssertEqual(app.shownSession.text, "hit one hit two")
        XCTAssertFalse(editor.undoManager?.canUndo == true)
    }

    func testHostedReplaceAllDropsNavigationAndSelectionRoundTripsBeforeFirstTurn() async throws {
        let hosted = try await makeHostedReplaceRow()
        let app = hosted.appState
        let editor = try hostedEditor(hosted)
        let original = editor.selectedRange()
        let navigation = app.editorNavigationGeneration
        try await assertReplaceAllDropped(hosted, via: .button) {
            app.stepEditorFindFromBarControl(.next)
            app.stepEditorFindFromBarControl(.previous)
            XCTAssertGreaterThan(app.editorNavigationGeneration, navigation)
            XCTAssertEqual(app.editorFindHost.controller.session?.currentMatch?.range, original)
        }
        try await assertReplaceAllDropped(hosted, via: .button) {
            editor.textSelection = NSRange(location: 4, length: 0)
            XCTAssertNotEqual(editor.selectedRange(), original)
            editor.textSelection = original
            XCTAssertEqual(editor.selectedRange(), original)
        }
        let generation = app.editorReplaceAuthorityGeneration
        editor.textSelection = NSRange(location: 4, length: 0)
        XCTAssertEqual(app.editorReplaceAuthorityGeneration, generation, "no selection observer survives the task")
    }

    func testHostedReplaceAllDropsKeyWindowAndInstallationRoundTripsBeforeFirstTurn() async throws {
        let hosted = try await makeHostedReplaceRow()
        let app = hosted.appState
        try await assertReplaceAllDropped(hosted, via: .button) {
            self.designateKeyWindow(nil, in: hosted.group)
            self.designateKeyWindow(hosted.window, in: hosted.group)
            XCTAssertTrue(hosted.window.isKeyWindow)
        }

        let binding = app.editorDocumentBinding(for: app.shownSession)
        let installation = try XCTUnwrap(editorCoordinator(in: hosted.window)?.currentDocumentBindingInstallation)
        try await assertReplaceAllDropped(hosted, via: .button) {
            binding.onLifecycle(.revoked(installation))
            XCTAssertNil(app.editorBindingInstallations[installation])
            binding.onLifecycle(.installed(installation))
            XCTAssertTrue(app.editorBindingInstallations[installation] === app.shownSession)
        }
    }

    func testHostedReplaceAllButtonCannotFollowAnotherKeyWindowBeforeFirstTurn() async throws {
        let hosted = try await makeHostedReplaceRow()
        let app = hosted.appState
        let other = mountDesignatedKeyWorkspace(in: hosted.group, appState: app, originX: 40)
        _ = try await waitForReplacementField(in: other)
        try await waitUntil("the second window also has an installed editor") {
            guard let installation = self.editorCoordinator(in: other)?.currentDocumentBindingInstallation else {
                return false
            }
            return app.editorBindingInstallations[installation] === app.shownSession
                && self.editorTextView(in: other)?.text == app.shownSession.text
        }
        let otherEditor = try XCTUnwrap(editorTextView(in: other))
        let before = EditorReplaceEffectSnapshot(app, textView: otherEditor)
        try await assertReplaceAllDropped(hosted, via: .button) {
            self.designateKeyWindow(other, in: hosted.group)
            XCTAssertTrue(app.editorFindKeyWindow() === other)
        }
        let after = EditorReplaceEffectSnapshot(app, textView: otherEditor)
        XCTAssertEqual(after.viewText, before.viewText)
        XCTAssertEqual(after.canUndo, before.canUndo)
        XCTAssertEqual(after.canRedo, before.canRedo)
    }

    func testHostedReplaceAllMenuDropsTransientWriteFenceBeforeFirstTurn() async throws {
        let hosted = try await makeHostedReplaceRow()
        let app = hosted.appState
        let session = app.shownSession
        try await assertReplaceAllDropped(hosted, via: .menu) {
            try app.beginWorkspaceNamespaceMutation([session])
            app.endWorkspaceNamespaceMutation([session])
            XCTAssertEqual(app.editorReplaceAuthorizationDecision(for: session), .allowed)
        }
    }

    private enum ReplaceAllRoute {
        case button
        case menu
    }

    /// Send the mounted button's target/action synchronously, without a click animation
    /// or nested run loop between the action and the event under test.
    func pressReplaceAll(_ button: NSButton, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(button.isEnabled, file: file, line: line)
        let action = try XCTUnwrap(button.action, file: file, line: line)
        let target = try XCTUnwrap(button.target, file: file, line: line)
        XCTAssertTrue(NSApp.sendAction(action, to: target, from: button), file: file, line: line)
    }

    /// No suspension between the press, the event and reading the exact task to drain.
    private func assertReplaceAllDropped(
        _ hosted: HostedReplaceWorkspace,
        via route: ReplaceAllRoute,
        file: StaticString = #filePath,
        line: UInt = #line,
        transition: @MainActor () throws -> Void
    ) async throws {
        let app = hosted.appState
        let host = app.editorFindHost
        let button = try await waitForBarButton(EditorFindAccessibility.replaceAllButton, in: hosted.window)
        let before = try EditorReplaceEffectSnapshot(app, textView: hostedEditor(hosted))
        let action = host.replaceBatch.actionID
        let previous = host.replaceAllTask
        XCTAssertEqual(app.editorReplaceAuthorizationDecision(for: app.shownSession), .allowed, file: file, line: line)
        XCTAssertEqual(host.controller.session?.total, 2, file: file, line: line)
        switch route {
        case .button:
            try pressReplaceAll(button, file: file, line: line)
        case .menu:
            XCTAssertTrue(EditorFindCommandDelivery.performReplaceAll(), file: file, line: line)
        }
        let task = try XCTUnwrap(host.replaceAllTask, file: file, line: line)
        XCTAssertNotEqual(previous, task, "the command must have been accepted", file: file, line: line)
        XCTAssertEqual(host.replaceBatch.actionID, action, "the worker has not started", file: file, line: line)
        try transition()
        await task.value
        try assertReplaceAllDidNotStart(hosted, since: before, action: action, file: file, line: line)
        XCTAssertNil(host.replaceStatus, "an obsolete press cannot publish into the row", file: file, line: line)
        XCTAssertNil(host.lastReplaceAnnouncement, file: file, line: line)
    }

    private func assertReplaceAllDidNotStart(
        _ hosted: HostedReplaceWorkspace,
        since before: EditorReplaceEffectSnapshot,
        action: UInt64,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let host = hosted.appState.editorFindHost
        let state = host.replaceBatch
        try assertHostedBatchDidNotWrite(hosted, since: before, file: file, line: line)
        XCTAssertEqual(
            state.actionID,
            action,
            "even a drained worker would advance the action ID",
            file: file,
            line: line
        )
        XCTAssertEqual(state.activity, .idle, file: file, line: line)
        XCTAssertTrue(state.progress.isEmpty, file: file, line: line)
        XCTAssertNil(state.preparationTask, file: file, line: line)
        XCTAssertNil(state.lastResult, file: file, line: line)
        XCTAssertNil(host.replaceAuthority.lastAuthorizationRecord, file: file, line: line)
        XCTAssertEqual(host.controller.replacementScheduleCount, 0, file: file, line: line)
    }
}
