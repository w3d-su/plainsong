import AppKit
@testable import EditorKit
import Foundation
@testable import Plainsong
import XCTest

/// R6/R8. STTextView can repeat a selection notification while a press prepares. Only a
/// selection that moved may drop that press, or the press that follows it.
@MainActor
extension EditorFindHostedGateTests {
    func testHostedPreparingReplaceAllIgnoresARepeatedSelectionNotification() async throws {
        let hosted = try await makeHostedReplaceRow()
        let presses = try await prepareReplaceAll(hosted, thenPressAgain: false)
        try postDuplicateSelectionNotification(in: hosted)
        await presses.finish()
        try assertReplacedOnce(hosted, since: presses.before, action: presses.action, text: "NEW one NEW two")
    }

    func testHostedSecondReplaceAllIgnoresARepeatedSelectionNotificationWhileTheFirstPrepares() async throws {
        let hosted = try await makeHostedReplaceRow()
        let presses = try await prepareReplaceAll(hosted, thenPressAgain: true)
        try postDuplicateSelectionNotification(in: hosted)
        await presses.finish()
        try assertReplacedOnce(hosted, since: presses.before, action: presses.action, text: "NEW one NEW two")
    }

    func testHostedPreparingReplaceAllDropsASelectionRoundTrip() async throws {
        try await assertSelectionRoundTripDropsReplaceAll(pressedTwice: false)
    }

    func testHostedSecondReplaceAllDropsASelectionRoundTripWhileTheFirstPrepares() async throws {
        try await assertSelectionRoundTripDropsReplaceAll(pressedTwice: true)
    }

    private func assertSelectionRoundTripDropsReplaceAll(
        pressedTwice: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let hosted = try await makeHostedReplaceRow()
        let editor = try hostedEditor(hosted)
        let original = editor.selectedRange()
        let presses = try await prepareReplaceAll(hosted, thenPressAgain: pressedTwice)
        let generation = hosted.appState.editorReplaceAuthorityGeneration
        XCTAssertFalse(presses.token.isCancelled, file: file, line: line)
        editor.textSelection = NSRange(location: 4, length: 0)
        editor.textSelection = original
        XCTAssertEqual(editor.selectedRange(), original, file: file, line: line)
        XCTAssertTrue(presses.token.isCancelled, file: file, line: line)
        XCTAssertEqual(
            hosted.appState.editorReplaceAuthorityGeneration,
            generation + 1,
            "a plan that is already stale does not advance the generation again",
            file: file,
            line: line
        )
        await presses.finish()
        XCTAssertEqual(hosted.appState.editorFindHost.replaceBatch.lastResult, .superseded, file: file, line: line)
        XCTAssertNil(hosted.appState.editorFindHost.replaceBatch.preparationTask, file: file, line: line)
        try assertHostedBatchDidNotWrite(hosted, since: presses.before, file: file, line: line)
    }

    /// Bar presses whose first one is held in its worker. A second one has not had its first
    /// turn yet, so a caller must not suspend before the event under test.
    private struct PreparingPresses {
        let hold: HostedReplaceBatchHold
        let token: EditorReplaceBatchCancellation
        let tasks: [Task<Void, Never>]
        let before: EditorReplaceEffectSnapshot
        /// The action before the press that may still commit.
        let action: UInt64

        func finish() async {
            hold.release()
            for task in tasks {
                await task.value
            }
        }
    }

    private func prepareReplaceAll(
        _ hosted: HostedReplaceWorkspace,
        thenPressAgain: Bool
    ) async throws -> PreparingPresses {
        let host = hosted.appState.editorFindHost
        let button = try await waitForBarButton(EditorFindAccessibility.replaceAllButton, in: hosted.window)
        let before = try EditorReplaceEffectSnapshot(hosted.appState, textView: hostedEditor(hosted))
        var action = host.replaceBatch.actionID
        let hold = try await startHeldBarReplaceAll(hosted) { try pressReplaceAll(button) }
        let first = try XCTUnwrap(host.replaceAllTask)
        let token = try XCTUnwrap(host.replaceBatch.cancellation)
        var tasks = [first]
        if thenPressAgain {
            action = host.replaceBatch.actionID
            let generation = hosted.appState.editorReplaceAuthorityGeneration
            try pressReplaceAll(button)
            let second = try XCTUnwrap(host.replaceAllTask)
            XCTAssertNotEqual(first, second)
            XCTAssertEqual(hosted.appState.editorReplaceAuthorityGeneration, generation, "both plans share it")
            tasks.append(second)
        }
        return PreparingPresses(hold: hold, token: token, tasks: tasks, before: before, action: action)
    }
}
