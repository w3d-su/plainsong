@testable import MarkdownCore
import XCTest

/// `_` and `"` typed at a bare caret inside a word. `[[` and `]]` mark the selection,
/// `<caret>` a caret.
final class AutoPairingWordCharacterTests: XCTestCase {
    func testUnderscoreAndQuoteAfterAWordCharacterStayUnpaired() {
        for (input, text) in [
            ("_", "snake<caret>"), ("_", "MAX<caret>"), ("_", "v2<caret>"), ("_", "中文<caret>"),
            ("_", "e\u{301}<caret>"), ("_", "𝑥<caret>"), ("\"", "5<caret>"), ("\"", "said<caret>"),
        ] {
            XCTAssertNil(edit(.type(input, fileKind: .markdown), in: text), "\(input) after \(text)")
        }
    }

    func testUnderscoreAfterConnectorPunctuationStaysUnpaired() {
        let underscore = MarkdownEditCommand.type("_", fileKind: .markdown)
        for text in ["foo_<caret>bar", "__<caret>", "foo＿<caret>"] {
            XCTAssertNil(edit(underscore, in: text), text)
        }
        assertEdit(underscore, from: "_<caret>_", to: "__<caret>")
        assertEdit(underscore, from: "foo_[[bar]]", to: "foo__[[bar]]_")
        assertEdit(.type("\"", fileKind: .markdown), from: "_<caret>", to: "_\"<caret>\"")
    }

    func testUnderscoreAndQuotePairAfterSpacePunctuationOrLineStart() {
        let underscore = MarkdownEditCommand.type("_", fileKind: .markdown)
        let quote = MarkdownEditCommand.type("\"", fileKind: .markdown)
        assertEdit(underscore, from: "<caret>", to: "_<caret>_")
        assertEdit(underscore, from: "word <caret>", to: "word _<caret>_")
        assertEdit(underscore, from: "(<caret>", to: "(_<caret>_")
        assertEdit(underscore, from: "a\n<caret>", to: "a\n_<caret>_")
        assertEdit(quote, from: "said <caret>", to: "said \"<caret>\"")
        assertEdit(quote, from: "「<caret>", to: "「\"<caret>\"")
    }

    func testWordCharacterRuleKeepsWrappingAndSkipOver() {
        assertEdit(.type("_", fileKind: .markdown), from: "snake[[case]]", to: "snake_[[case]]_")
        assertEdit(.type("\"", fileKind: .markdown), from: "\"hi<caret>\"", to: "\"hi\"<caret>")
        assertEdit(.type("_", fileKind: .markdown), from: "_hi<caret>_", to: "_hi_<caret>")
    }

    private func assertEdit(
        _ command: MarkdownEditCommand,
        from rawInput: String,
        to rawExpected: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let input = Marked(rawInput)
        let expected = Marked(rawExpected)
        guard let edit = MarkdownEditing.apply(command, to: input.text, selection: input.selection) else {
            return XCTFail("Expected an edit for \(rawInput.debugDescription)", file: file, line: line)
        }
        let result = NSMutableString(string: input.text)
        result.replaceCharacters(in: edit.replacementRange, with: edit.replacementString)
        XCTAssertEqual(result as String, expected.text, file: file, line: line)
        XCTAssertEqual(edit.newSelection, expected.selection, file: file, line: line)
    }

    private func edit(_ command: MarkdownEditCommand, in rawInput: String) -> MarkdownEditResult? {
        let input = Marked(rawInput)
        return MarkdownEditing.apply(command, to: input.text, selection: input.selection)
    }
}

/// Text with a `[[selection]]` or a `<caret>`.
private struct Marked {
    let text: String
    let selection: NSRange

    init(_ raw: String) {
        if let start = raw.range(of: "[["), let end = raw.range(of: "]]") {
            let location = raw[..<start.lowerBound].utf16.count
            let length = raw[start.upperBound ..< end.lowerBound].utf16.count
            text = String(raw[..<start.lowerBound]) + raw[start.upperBound ..< end.lowerBound] + raw[end.upperBound...]
            selection = NSRange(location: location, length: length)
        } else if let caret = raw.range(of: "<caret>") {
            text = String(raw[..<caret.lowerBound]) + raw[caret.upperBound...]
            selection = NSRange(location: raw[..<caret.lowerBound].utf16.count, length: 0)
        } else {
            text = raw
            selection = NSRange(location: 0, length: 0)
        }
    }
}
