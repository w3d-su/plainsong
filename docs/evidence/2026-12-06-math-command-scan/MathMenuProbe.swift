import AppKit
@testable import EditorKit
@testable import MarkdownCore
@testable import Plainsong
import XCTest

@MainActor
extension AppBackedEditorPerformanceTests {
    func testMathMenuPublishesTheExpectedEdit() async throws {
        let corpus = try Self.fixtureText("Fixtures/large-1mb.md")
        let fixtures = [
            ("unicode", String(repeating: "段落😀 abc\r\n", count: 8192)),
            ("large", corpus + "\n\n"),
        ]
        for (name, prefix) in fixtures {
            for display in [false, true] {
                for sample in 0 ..< 3 {
                    let source = prefix + "target"
                    let fixture = try await makeAppFixture(
                        source: source, directoryPrefix: "MathMenuProbe", fileName: "doc.md"
                    )
                    defer { tearDownAppFixture(fixture) }
                    let editor = fixture.editor
                    editor.window.makeKeyAndOrderFront(nil)
                    XCTAssertTrue(editor.window.makeFirstResponder(editor.textView))
                    let start = prefix.utf16.count
                    editor.textView.textSelection = NSRange(location: start, length: 6)
                    await settleScheduledSwiftUIUpdate(in: editor)
                    let revision = fixture.session.version
                    let action = display ? NSSelectorFromString("plainsongFormatInsertDisplayMath:")
                        : NSSelectorFromString("plainsongFormatInsertInlineMath:")
                    let begin = DispatchTime.now().uptimeNanoseconds
                    let sent = NSApp.sendAction(action, to: editor.textView, from: nil)
                    let elapsed = DispatchTime.now().uptimeNanoseconds - begin
                    XCTAssertTrue(sent)
                    let padding = name == "unicode" ? "\n" : ""
                    let expected = prefix + (display ? padding + "$$\ntarget\n$$" : "$target$")
                    XCTAssertTrue(editor.textView.text == expected, "Editor text after dispatch")
                    XCTAssertTrue(fixture.session.text == expected, "Session text after dispatch")
                    XCTAssertEqual(fixture.session.version, revision + 1)
                    let selectionStart = start + (display ? padding.utf16.count + 3 : 1)
                    XCTAssertEqual(editor.textView.selectedRange(), NSRange(location: selectionStart, length: 6))
                    print("MATH_MENU \(name) \(display ? "display" : "inline") \(sample) \(elapsed)")
                }
            }
        }
    }
}
