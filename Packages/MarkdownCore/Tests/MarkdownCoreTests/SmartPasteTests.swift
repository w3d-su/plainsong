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
        for (url, destination) in [
            ("https://example.com/search?q=(swift)#results", "<https://example.com/search?q=(swift)#results>"),
            ("https://example.com/a)b", "<https://example.com/a)b>"),
            ("https://example.com/a(b", "<https://example.com/a(b>"),
            ("file:///Users/me/a).md", "<file:///Users/me/a).md>"),
            ("https://example.com/a<b>c", "<https://example.com/a\\<b\\>c>"),
            ("https://example.com/a\\", "<https://example.com/a\\\\>"),
            ("https://example.com/a\\>b", "<https://example.com/a\\\\\\>b>"),
            ("https://example.com/a\\\\", "<https://example.com/a\\\\\\\\>"),
        ] {
            let replacement = SmartPaste.linkReplacement(selection: "Read 🧪", url: url)
            XCTAssertEqual(replacement, "[Read 🧪](\(destination))", url)
            XCTAssertEqual(replacement.flatMap(MarkdownLinkSelection.label(in:)), "Read 🧪", url)
        }
    }

    func testQueriesAndFragmentsStayBareAndControlCharactersFallThrough() {
        for url in ["https://example.com/post?tag=swift#results", "obsidian://open?vault=notes", "tel:+886212345678"] {
            XCTAssertEqual(SmartPaste.linkReplacement(selection: "Read", url: url), "[Read](\(url))")
        }
        XCTAssertNil(SmartPaste.linkReplacement(selection: "Read", url: "https://example.com/a\u{1}b"))
    }

    func testImageDestinationEscapesEachDelimiterIndependently() {
        XCTAssertEqual(SmartPaste.imageInsertion(relativePath: "a<b>c\\"), "![](<a\\<b\\>c%5C>)")
        XCTAssertEqual(SmartPaste.imageInsertion(relativePath: "a\r\nb.png"), "![](a%0D%0Ab.png)")
        XCTAssertEqual(SmartPaste.imageInsertion(relativePath: "a\\b).png"), "![](<a%5Cb).png>)")
        XCTAssertEqual(SmartPaste.imageInsertion(relativePath: "50% off.png"), "![](<50%25 off.png>)")
    }

    func testImageInsertionEncodesPercentAndBackslashInFileNames() {
        for (path, destination) in [
            ("a%0Ab.png", "a%250Ab.png"), ("a\nb.png", "a%0Ab.png"),
            ("a%20b.png", "a%2520b.png"), ("100%.png", "100%25.png"),
            ("assets/a\\b.png", "assets/a%5Cb.png"),
        ] {
            XCTAssertEqual(SmartPaste.imageInsertion(relativePath: path), "![](\(destination))", path)
        }
    }

    /// Markdown decodes `&amp;` in a destination. A URL escapes the ampersand and an image path
    /// percent-encodes it, because the thumbnail loader does not read a backslash escape.
    func testCharacterReferencesStayLiteral() {
        for (url, destination) in [
            (#"https://example.com/?a=1&amp;b=2"#, #"https://example.com/?a=1\&amp;b=2"#),
            (#"https://example.com/a&#10;b"#, #"https://example.com/a\&#10;b"#),
            (#"https://example.com/(x)?q=&copy;"#, #"<https://example.com/(x)?q=\&copy;>"#),
            (#"https://example.com/a\&amp;b"#, #"<https://example.com/a\\\&amp;b>"#),
            (#"https://example.com/?a=1&copy=2&b=3"#, #"https://example.com/?a=1&copy=2&b=3"#),
        ] {
            let replacement = SmartPaste.linkReplacement(selection: "Read", url: url)
            XCTAssertEqual(replacement, "[Read](\(destination))", url)
            XCTAssertEqual(replacement.flatMap(MarkdownLinkSelection.label(in:)), "Read", url)
        }
        for (path, destination) in [
            ("a&amp;b.png", "a%26amp;b.png"), ("a&#10;b.png", "a%26#10;b.png"),
            ("a&amp;b (1).png", "<a%26amp;b (1).png>"), ("R&D.png", "R&D.png"),
        ] {
            XCTAssertEqual(SmartPaste.imageInsertion(relativePath: path), "![](\(destination))", path)
        }
    }

    func testPastedURLKeepsItsOwnPercentEscapes() {
        for url in ["https://example.com/a%20b%0Ac%5Cd?q=100%25", "file:///Users/me/a%20b.md"] {
            XCTAssertEqual(SmartPaste.linkReplacement(selection: "Read", url: url), "[Read](\(url))")
        }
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

    func testBug06RejectsUnsafeSchemesAndEscapesDestinationEdgeCases() {
        XCTAssertFalse(SmartPaste.isSingleURL("javascript:alert(1)"))
        XCTAssertFalse(SmartPaste.isSingleURL("JAVASCRIPT:alert(1)"))
        XCTAssertFalse(SmartPaste.isSingleURL("HTTP:///no-host"))
        XCTAssertFalse(SmartPaste.isSingleURL("HTTPS://"))
        XCTAssertFalse(SmartPaste.isSingleURL("todo:fix"))
        XCTAssertFalse(SmartPaste.isSingleURL("://example.com"))
        XCTAssertTrue(SmartPaste.isSingleURL("HTTPS://example.com/ok"))
        XCTAssertEqual(SmartPaste.imageInsertion(relativePath: "a\nb.png"), "![](a%0Ab.png)")
    }
}
