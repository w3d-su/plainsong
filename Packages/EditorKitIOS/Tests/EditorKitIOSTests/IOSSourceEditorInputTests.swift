@testable import EditorKitIOS
import MarkdownCore
import UIKit
import XCTest

final class IOSSourceEditorInputTests: XCTestCase {
    @MainActor
    func testTypingFirstFenceKeepsDocumentBOMAndIndentation() {
        let prefix = "\u{FEFF}  "
        let suffix = "\r\n```\r\nexisting\r\n```"
        let harness = IOSEditorHarness(text: prefix + suffix)
        harness.placeCaret(at: prefix.utf16.count)
        for key in "```Sw\n" {
            harness.textView.insertText(String(key))
        }
        let inside = prefix + "```Sw\r\n  "
        let expected = inside + "\r\n  ```" + suffix
        XCTAssertTrue(harness.session.text.utf8.elementsEqual(expected.utf8))
        XCTAssertEqual(harness.textView.selectedRange, NSRange(location: inside.utf16.count, length: 0))
    }

    @MainActor
    func testEnterPreservesExistingFencesWhenTypingOrRevisitingAnOpener() {
        let harness = IOSEditorHarness(text: "\n```\ncode\n```")
        harness.placeCaret(at: 0)
        for key in ["`", "`", "`", "j", "s", "\n"] {
            harness.textView.insertText(key)
        }
        XCTAssertEqual(harness.session.text, "```js\n\n```\n```\ncode\n```")

        let existing = IOSEditorHarness(text: "```js\ncode\n```\n```")
        existing.placeCaret(at: 5)
        existing.textView.insertText("\n")
        XCTAssertEqual(existing.session.text, "```js\n\ncode\n```\n```")
    }

    @MainActor
    func testBackspaceAboveExistingFenceWithLongTail() {
        let tail = String(repeating: String(repeating: "a", count: 63) + "\n", count: 1600)
        let original = "\n```\ncode\n```\n" + tail
        let harness = IOSEditorHarness(text: original)
        harness.placeCaret(at: 0)
        for key in "```swift" {
            harness.textView.insertText(String(key))
        }
        // Reproduce iOS 27's whole-line storage batches even on runtimes that only
        // include the trailing newline when driving UITextView directly.
        let observer = NotificationCenter.default.addObserver(
            forName: NSTextStorage.willProcessEditingNotification,
            object: harness.textView.textStorage,
            queue: nil
        ) { notification in
            guard let storage = notification.object as? NSTextStorage,
                  storage.editedMask.contains(.editedCharacters) else { return }
            let line = (storage.string as NSString).lineRange(for: NSRange(location: 0, length: 0))
            storage.edited(.editedAttributes, range: line, changeInLength: 0)
        }
        harness.textView.insertText("x")
        XCTAssertTrue(harness.controller.typedFenceOpener.ends(at: harness.textView.selectedRange))
        harness.textView.deleteBackward()
        NotificationCenter.default.removeObserver(observer)
        XCTAssertTrue(harness.controller.typedFenceOpener.ends(at: harness.textView.selectedRange))
        for key in "\nlet n = 1" {
            harness.textView.insertText(String(key))
        }
        XCTAssertTrue(harness.session.text.utf8.elementsEqual(("```swift\nlet n = 1\n```" + original).utf8))
    }

    @MainActor
    func testBackspaceBeforeNewlineKeepsNewOpenerAboveExistingFence() {
        for typo in ["x", "😀"] {
            let harness = IOSEditorHarness(text: "\n```\ncode\n```")
            harness.placeCaret(at: 0)
            for key in "```swift" {
                harness.textView.insertText(String(key))
            }
            harness.textView.insertText(typo)
            harness.textView.deleteBackward()
            XCTAssertEqual(harness.session.text, "```swift\n```\ncode\n```")
            harness.textView.insertText("\n")
            XCTAssertEqual(harness.session.text, "```swift\n\n```\n```\ncode\n```")
        }
    }

    @MainActor
    func testTypingLanguageBeforeNewlineTracksOnlyTheInsertedTextUntilCaretMoves() {
        let harness = IOSEditorHarness(text: "\n```\ncode\n```")
        harness.placeCaret(at: 0)
        for key in "```swift" {
            harness.textView.insertText(String(key))
        }
        XCTAssertTrue(harness.controller.typedFenceOpener.ends(at: harness.textView.selectedRange))
        harness.placeCaret(at: 0)
        harness.placeCaret(at: 8)
        harness.textView.insertText("\n")
        XCTAssertEqual(harness.session.text, "```swift\n\n```\ncode\n```")
    }

    @MainActor
    func testTextKit2SurfaceAcceptsTraditionalChineseEmojiAndPasteOnceEach() {
        let harness = IOSEditorHarness(text: "")
        XCTAssertTrue(harness.controller.isTextKit2)
        XCTAssertNotNil(harness.textView.textLayoutManager)
        XCTAssertNil(harness.textView.viewportOverride)

        let version = harness.session.version
        harness.textView.insertText("繁體輸入")
        XCTAssertEqual(harness.textView.textStorage.string, "繁體輸入")
        XCTAssertEqual(harness.session.text, "繁體輸入")
        XCTAssertEqual(harness.session.version, version + 1)

        harness.textView.insertText("😀")
        XCTAssertEqual(harness.session.version, version + 2)
        let emojiLocation = iosUTF16("繁體輸入")
        XCTAssertEqual(iosUTF16("😀"), 2)
        harness.textView.selectedRange = NSRange(location: emojiLocation, length: 2)
        XCTAssertEqual(harness.textView.selectedRange.length, 2)

        let beforePaste = harness.session.version
        harness.placeCaret(at: iosUTF16(harness.textView.textStorage.string))
        harness.textView.insertText("貼上\n第二行")
        XCTAssertEqual(harness.session.version, beforePaste + 1)
        XCTAssertTrue(harness.textView.textStorage.string.hasSuffix("貼上\n第二行"))
        XCTAssertEqual(harness.session.text, harness.textView.textStorage.string)
    }

    @MainActor
    func testRepeatedTabAtLastTableCellDoesNotPublishAnEdit() {
        let source = "中文|日本語\n---|---\n韓國|👍🏽尾"
        let harness = IOSEditorHarness(text: source)
        let version = harness.session.version
        harness.placeCaret(at: (source as NSString).range(of: "韓國").location)
        for _ in 0 ..< 2 {
            harness.textView.insertText("\t")
            XCTAssertEqual(harness.textView.selectedRange, (source as NSString).range(of: "👍🏽尾"))
            XCTAssertEqual(harness.textView.textStorage.string, source)
            XCTAssertEqual(harness.session.version, version)
        }
    }

    @MainActor
    func testEnterTabPairFenceAndTableUseMarkdownEditingOnce() throws {
        let list = IOSEditorHarness(text: "- 中文 item")
        list.placeCaret(at: iosUTF16("- 中文 item"))
        let listVersion = list.session.version
        list.textView.insertText("\n")
        XCTAssertEqual(list.textView.textStorage.string, "- 中文 item\n- ")
        XCTAssertEqual(list.session.version, listVersion + 1)

        let indent = IOSEditorHarness(text: "- one\n- two\nparagraph")
        indent.textView.selectedRange = NSRange(location: 0, length: iosUTF16("- one\n- two"))
        indent.textView.insertText("\t")
        XCTAssertEqual(indent.textView.textStorage.string, "    - one\n    - two\nparagraph")

        let outdent = IOSEditorHarness(text: "    - item")
        outdent.placeCaret(at: iosUTF16("    - item"))
        let command = try XCTUnwrap(
            outdent.textView.keyCommands?.first { $0.input == "\t" && $0.modifierFlags.contains(.shift) }
        )
        outdent.textView.perform(command.action, with: nil)
        XCTAssertEqual(outdent.textView.textStorage.string, "- item")

        let pair = IOSEditorHarness(text: "中文")
        pair.textView.selectedRange = NSRange(location: 0, length: iosUTF16("中文"))
        pair.textView.insertText("*")
        XCTAssertEqual(pair.textView.textStorage.string, "*中文*")

        let fence = IOSEditorHarness(text: "```")
        fence.placeCaret(at: 3)
        fence.textView.insertText("\n")
        XCTAssertEqual(fence.textView.textStorage.string, "```\n\n```")

        let tableSource = "| a | b |\n| --- | --- |\n| 1 | 2 |"
        let table = IOSEditorHarness(text: tableSource)
        let caret = iosUTF16(tableSource)
        table.placeCaret(at: caret)
        let expected = try XCTUnwrap(MarkdownEditing.apply(
            .insertNewline(fileKind: .markdown),
            to: tableSource,
            selection: NSRange(location: caret, length: 0)
        ))
        let raw = (tableSource as NSString).replacingCharacters(
            in: NSRange(location: caret, length: 0),
            with: "\n"
        )
        XCTAssertNotEqual(expected.replacementString, "\n")
        table.textView.insertText("\n")
        let applied = (tableSource as NSString).replacingCharacters(
            in: expected.replacementRange,
            with: expected.replacementString
        )
        XCTAssertEqual(table.textView.textStorage.string, applied)
        XCTAssertNotEqual(table.textView.textStorage.string, raw)
    }

    @MainActor
    func testDeferredStatisticsRepublishTheEditorSnapshot() async {
        let harness = IOSEditorHarness(text: "hello")
        let republished = expectation(description: "deferred statistics republished")
        republished.assertForOverFulfill = false
        let observation = harness.controller.observe { event in
            guard case let .snapshotChanged(snapshot) = event else { return }
            if snapshot.document.text == "hello!",
               snapshot.document.statistics == TextStatistics(text: "hello!")
            {
                republished.fulfill()
            }
        }
        defer { observation.cancel() }
        harness.placeCaret(at: iosUTF16("hello"))
        harness.textView.insertText("!")
        // The session counts after its 300 ms pause, at utility priority.
        await fulfillment(of: [republished], timeout: 5)
        XCTAssertEqual(harness.session.statistics, TextStatistics(text: "hello!"))
    }
}
