import AppKit
@testable import EditorKit
import STTextView
import XCTest

@MainActor
extension EditorDocumentBindingLifecycleTests {
    func testCompletionRevokingLiveBindingClearsFenceAfterCancellation() throws {
        let (_, fixture) = try makeLinkFixture(source: "\n```\ncode\n```")
        defer {
            MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: fixture.coordinator)
            fixture.window.orderOut(nil)
        }
        let editor = fixture.textView
        editor.textSelection = NSRange(location: 0, length: 0)
        for key in "```js" {
            editor.insertText(String(key), replacementRange: .notFound)
        }
        editor.cancelComplete(nil)
        let caret = editor.selectedRange()
        XCTAssertTrue(editor.typedFenceOpener.ends(at: caret))
        assertCompletionEnded(in: fixture)
        fixture.coordinator.revokeInstalledDocumentBinding(in: editor)
        XCTAssertNil(fixture.coordinator.installedDocument.installedBindingID)
        XCTAssertEqual(editor.selectedRange(), caret)
        XCTAssertFalse(editor.typedFenceOpener.ends(at: caret))
    }

    func testCompletionOptionCommandsMatchEditorInFencesListsAndTables() async throws {
        let table = "A|B\n---|---\n"
        for (key, code) in [("\r", UInt16(36)), ("\t", UInt16(48))] {
            let tableCell = key == "\t" ? (table + ":sm", "|next") : (table + "first|:sm", "")
            for (prefix, suffix) in [("```sw", ""), ("- :sm", ""), tableCell] {
                let source = prefix + suffix
                let caret = NSRange(location: prefix.utf16.count, length: 0)
                var baseline: (String, NSRange)?
                for withPopup in [false, true] {
                    let (model, fixture) = try makeLinkFixture(source: source)
                    defer {
                        MarkdownTextView.dismantleNSView(fixture.scrollView, coordinator: fixture.coordinator)
                        fixture.window.orderOut(nil)
                    }
                    let editor = fixture.textView
                    editor.textSelection = caret
                    if withPopup {
                        fixture.scrollView.layoutSubtreeIfNeeded()
                        fixture.window.displayIfNeeded()
                        editor.complete(nil)
                        try await waitForCompletion { editor.isCompletionActive }
                    }
                    try NSApp.sendEvent(completionEvent(key, code, .option, in: fixture))
                    XCTAssertEqual(Self.text(in: editor), model.sourceA)
                    XCTAssertTrue(fixture.coordinator.recentCompletionIDs.isEmpty)
                    assertCompletionEnded(in: fixture)
                    if let baseline {
                        XCTAssertEqual(model.sourceA, baseline.0, source)
                        XCTAssertEqual(editor.selectedRange(), baseline.1, source)
                    } else {
                        XCTAssertTrue(model.sourceA != source || editor.selectedRange() != caret, source)
                        baseline = (model.sourceA, editor.selectedRange())
                    }
                }
            }
        }
    }
}
