@testable import MarkdownCore
@testable import Plainsong
import XCTest

/// The preview reports a task checkbox by the source line its parser counted. The write
/// back must find that same line: only LF, CR and CRLF end one, and the task may sit
/// inside block quotes.
@MainActor
final class PreviewCheckboxWritebackLineTests: XCTestCase {
    func testWritebackDoesNotCountUnicodeSeparatorsAsLineEndings() {
        // Pasted text often carries U+2028. The parser keeps it inside line 1, so the
        // second task is on line 2 however many of these come before it.
        for separator in ["\u{2028}", "\u{2029}", "\u{0085}", "\u{000B}", "\u{000C}"] {
            let text = "- [ ] first\(separator)still first\n- [ ] second\n- [ ] third"
            XCTAssertEqual(
                writeback(text, line: 2, checked: true),
                "- [ ] first\(separator)still first\n- [x] second\n- [ ] third",
                "U+\(String(separator.unicodeScalars.first?.value ?? 0, radix: 16))"
            )
        }
    }

    func testWritebackCountsLFCRAndCRLFAsLineEndings() {
        XCTAssertEqual(writeback("a\n- [ ] b\n- [ ] c", line: 3, checked: true), "a\n- [ ] b\n- [x] c")
        XCTAssertEqual(writeback("a\r\n- [ ] b\r\n- [ ] c", line: 3, checked: true), "a\r\n- [ ] b\r\n- [x] c")
        XCTAssertEqual(writeback("a\r- [ ] b\r- [ ] c", line: 3, checked: true), "a\r- [ ] b\r- [x] c")
    }

    func testWritebackReachesTasksInsideBlockQuotes() {
        XCTAssertEqual(writeback("> - [ ] quoted", line: 1, checked: true), "> - [x] quoted")
        XCTAssertEqual(writeback("> > 1. [x] nested", line: 1, checked: false), "> > 1. [ ] nested")
        XCTAssertEqual(writeback(">- [ ] tight", line: 1, checked: true), ">- [x] tight")
        XCTAssertEqual(
            writeback("> intro\n>\n> * [ ] second", line: 3, checked: true),
            "> intro\n>\n> * [x] second"
        )
    }

    func testRedundantClicksPreserveTaskSpelling() {
        XCTAssertEqual(writeback("- - [X] done", line: 1, checked: true), "- - [X] done")
        XCTAssertEqual(writeback("> - [\t] open", line: 1, checked: false), "> - [\t] open")
        XCTAssertEqual(writeback("> - [\t] open", line: 1, checked: true), "> - [x] open")
    }

    func testWritebackLeavesLinesWithoutATaskMarkerAlone() {
        for text in ["> quoted [ ] text", "plain [ ] text", "> - plain item"] {
            XCTAssertEqual(writeback(text, line: 1, checked: true), text)
        }
    }

    private func writeback(_ text: String, line: Int, checked: Bool) -> String {
        let appState = AppState(shownSession: DocumentSession(text: text, fileKind: .markdown))
        appState.setTaskCheckbox(
            line: line,
            checked: checked,
            version: appState.shownSession.version,
            in: appState.shownSession
        )
        return appState.shownSession.text
    }
}
