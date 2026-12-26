@testable import MarkdownCore
import XCTest

final class SmartPasteTests: XCTestCase {
    func testSingleURLDetectorAcceptsURLsAndRejectsPlainOrMultilineText() {
        XCTAssertTrue(SmartPaste.isSingleURL("https://example.com/post?tag=swift#section"))
        XCTAssertTrue(SmartPaste.isSingleURL("mailto:hello@example.com"))

        XCTAssertFalse(SmartPaste.isSingleURL(""))
        XCTAssertFalse(SmartPaste.isSingleURL("example.com"))
        XCTAssertFalse(SmartPaste.isSingleURL("not a url"))
        XCTAssertFalse(SmartPaste.isSingleURL("https://example.com\nhttps://example.org"))
        XCTAssertFalse(SmartPaste.isSingleURL("https://example.com trailing"))
        XCTAssertFalse(SmartPaste.isSingleURL("https://"))
    }

    func testSingleURLDetectorAcceptsSchemeLinksAndRejectsColonText() {
        for link in [
            "HTTPS://example.com", "ftp://example.com/file", "file:///Users/me/notes.md",
            "obsidian://open?vault=notes", "x-devonthink-item://ABC", "mailto:hello@example.com",
            "MAILTO:hello@example.com", "tel:+886212345678",
        ] {
            XCTAssertTrue(SmartPaste.isSingleURL(link), link)
        }
        for text in [
            "Foo::bar", "std::vector", "localhost:3000", "key:value", "note:draft", "TODO:later",
            "javascript:alert(1)", "data:text/plain,hi", "C:\\Users",
        ] {
            XCTAssertFalse(SmartPaste.isSingleURL(text), text)
            XCTAssertNil(SmartPaste.linkReplacement(selection: "Selected text", url: text), text)
        }
    }

    func testEmptyOrDisallowedLinksPasteAsText() {
        for text in [
            "mailto:", "tel:", "ftp://", "file://", "obsidian://", "mailto://", "tel://",
            "javascript://%0aalert(1)", "vbscript://foo", "data://text/plain,hi", "JaVaScRiPt://foo",
        ] {
            XCTAssertFalse(SmartPaste.isSingleURL(text), text)
            XCTAssertNil(SmartPaste.linkReplacement(selection: "Selected text", url: text), text)
        }
    }

    func testLinkReplacementRequiresNonEmptySelectionAndSingleURL() {
        XCTAssertEqual(
            SmartPaste.linkReplacement(selection: "Selected text", url: "https://example.com"),
            "[Selected text](https://example.com)"
        )

        XCTAssertNil(SmartPaste.linkReplacement(selection: "", url: "https://example.com"))
        XCTAssertNil(SmartPaste.linkReplacement(selection: "Selected text", url: "plain text"))
    }

    func testLinkReplacementQuotesDestinationsWithMarkdownDelimiters() {
        let url = "https://example.com/search?q=(swift)#results"
        let replacement = SmartPaste.linkReplacement(selection: "Selected text", url: url)
        XCTAssertEqual(replacement, "[Selected text](<https://example.com/search?q=(swift)#results>)")
        XCTAssertEqual(replacement.flatMap(MarkdownLinkSelection.label(in:)), "Selected text")
    }

    func testImageInsertionTextUsesPlainRelativePath() {
        XCTAssertEqual(
            SmartPaste.imageInsertion(relativePath: "assets/hero.png"),
            "![](assets/hero.png)"
        )
    }

    func testImageInsertionQuotesRelativePathWithMarkdownDelimiters() {
        XCTAssertEqual(
            SmartPaste.imageInsertion(relativePath: "assets/My Photo (final).png"),
            "![](<assets/My Photo (final).png>)"
        )
    }
}
