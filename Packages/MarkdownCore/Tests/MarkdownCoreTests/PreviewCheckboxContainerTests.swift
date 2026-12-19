@testable import MarkdownCore
import XCTest

final class PreviewCheckboxContainerTests: XCTestCase {
    func testFindsTheTaskInsideMixedContainersOnOneLine() throws {
        for prefix in [
            "- - ", "> - - ", "1. > - ", "- > - ", "  1. - ", "1. 2. ",
            ">1. >- ", "-\t- ", "  > > 123456789) * ", "+ > 0) ",
        ] {
            let text = "- [ ] 🌿\u{2028}- [ ] embedded\r\n\(prefix)[x] item [x] later\r- [ ] next"
            let marker = try XCTUnwrap(MarkdownEditing.previewCheckboxStateRange(in: text, line: 2), prefix)
            XCTAssertEqual(NSRange(marker, in: text), (text as NSString).range(of: "x"), prefix)
            var updated = text
            updated.replaceSubrange(marker, with: " ")
            XCTAssertEqual(updated, "- [ ] 🌿\u{2028}- [ ] embedded\r\n\(prefix)[ ] item [x] later\r- [ ] next")
        }
    }

    func testRecognizesOnlyAnInitialBOMAndTheParsersTaskStates() throws {
        for state in ["X", "x", " ", "\t"] {
            let text = "\u{FEFF}> - [\(state)] task\n\u{FEFF}- [ ] other"
            let marker = try XCTUnwrap(MarkdownEditing.previewCheckboxStateRange(in: text, line: 1))
            XCTAssertEqual(String(text[marker]), state)
            XCTAssertNil(MarkdownEditing.previewCheckboxStateRange(in: text, line: 2))
        }
    }

    func testNeverSearchesPastContentOrAnInvalidMarker() {
        for text in [
            "- parent - [ ] child", "- > prose [ ] text", "> [x] no list", "- -[x] text",
            "1234567890. [x] text", "３. [ ] text", "-\u{2028}[ ] text", "- [ ]no space",
            "- [x]\u{2028}more", "- [\u{00A0}] text", "- [!] text", "- [x", "-\r\n- [x] next",
        ] {
            XCTAssertNil(MarkdownEditing.previewCheckboxStateRange(in: text, line: 1), text)
        }
    }
}
