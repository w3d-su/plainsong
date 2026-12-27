import AppKit
@testable import EditorKit
import os
@testable import Plainsong
import XCTest

@MainActor
extension EditorFindHostedGateTests {
    /// Check the storage and the notification used by the worker in the mounted
    /// editor. One command may produce more than one character transaction.
    func testExportExitObservesHostedTypingDeletionAndSmartEdits() async throws {
        let hosted = try await makeHostedEditorWorkspace(source: "- item")
        let editor = try hostedEditor(hosted)
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: editor))
        editor.textSelection = NSRange(location: storage.length, length: 0)
        let changes = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil
        ) { notification in
            guard let source = notification.object as? NSTextStorage,
                  source.editedMask.contains(.editedCharacters) else { return }
            XCTAssertTrue(Thread.isMainThread)
            changes.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        let start = ContinuousClock.now
        let clock = OSAllocatedUnfairLock(initialState: start)
        let exit = ExportRendererExit(now: { clock.withLock { $0 } })
        let observer = exit.observeEdits()
        defer { NotificationCenter.default.removeObserver(observer) }

        @MainActor func check(_ expected: String, edit: () -> Void) {
            let before = changes.withLock { $0 }
            edit()
            XCTAssertEqual(storage.string, expected)
            XCTAssertGreaterThan(changes.withLock { $0 }, before)
            clock.withLock { $0 += .milliseconds(80) }
        }

        check("- itemx") { editor.insertText("x", replacementRange: editor.selectedRange()) }
        check("- item") { editor.deleteBackward(nil) }
        XCTAssertTrue(exit.arm())
        check("- item\n- ") { editor.insertNewline(nil) }
        XCTAssertEqual(exit.waitForEdit(), .success)
        check("- item\n- ()") { editor.insertText("(", replacementRange: editor.selectedRange()) }
    }
}
