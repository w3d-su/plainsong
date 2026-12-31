@testable import MarkdownCore
import XCTest

/// `SmartPaste.imageInsertion` writes a file name into Markdown, and
/// `MarkdownImageSourcePath` reads it back. The two must agree on every name.
final class MarkdownImageSourcePathTests: XCTestCase {
    func testInsertedPathsAreDistinctAndReadBackAsTheSameFile() throws {
        let paths = [
            "assets/hero.png", "assets/圖片.png", "assets/a#b.png", "assets/a?b.png",
            "assets/a\nb.png", "assets/a%0Ab.png", "assets/a%250Ab.png",
            "assets/a\rb.png", "assets/a%0Db.png",
            "assets/a\r\nb.png", "assets/a%0D%0Ab.png",
            "assets/a\\b.png", "assets/a%5Cb.png", "assets/a\\\\b.png",
            "assets/a%20b.png", "assets/100%.png", "assets/100%25.png", "assets/%zz.png",
            "assets/a\\\u{301}b.png", "assets/a%\u{301}b.png",
            "\na.png", "%0Aa.png",
        ]
        var destinations: Set<Data> = []
        for path in paths {
            let markdown = SmartPaste.imageInsertion(relativePath: path)
            let destination = try imageDestination(in: markdown)
            XCTAssertTrue(destinations.insert(Data(destination.utf8)).inserted, "two files share \(markdown)")
            XCTAssertEqual(
                try Data(XCTUnwrap(MarkdownImageSourcePath.candidates(for: destination).first).utf8),
                Data(path.utf8),
                markdown
            )
        }
    }

    func testEscapedSourceOffersTheDecodedPathThenTheLiteralOne() {
        XCTAssertEqual(MarkdownImageSourcePath.candidates(for: "a%20b.png"), ["a b.png", "a%20b.png"])
        XCTAssertEqual(MarkdownImageSourcePath.candidates(for: "%E5%9C%96.png"), ["圖.png", "%E5%9C%96.png"])
        XCTAssertEqual(
            MarkdownImageSourcePath.candidates(for: "a%250Ab.png"),
            ["a%0Ab.png", "a%250Ab.png"],
            "an escape is decoded once"
        )
    }

    func testSourceWithoutAUsableEscapeOffersOnlyTheLiteralPath() {
        for source in ["hero.png", "圖片.png", "100%.png", "50%_a%20b.png", "a%FF.png", "a%00.png"] {
            XCTAssertEqual(MarkdownImageSourcePath.candidates(for: source), [source], source)
        }
    }
}

private extension MarkdownImageSourcePathTests {
    /// Goes through the editor's image region, which refuses angle brackets.
    func imageDestination(in markdown: String) throws -> String {
        let storage = markdown as NSString
        let region = try XCTUnwrap(MarkdownInlineImageRegion(
            in: markdown,
            sourceRange: NSRange(location: 0, length: storage.length),
            altTextRange: NSRange(location: 2, length: 0),
            sourcePathRange: NSRange(location: 4, length: storage.length - 5)
        ), markdown)
        return storage.substring(with: region.sourcePathRange)
    }
}
