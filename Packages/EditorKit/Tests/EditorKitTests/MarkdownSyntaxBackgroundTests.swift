import AppKit
@testable import EditorKit
import XCTest

final class MarkdownSyntaxBackgroundTests: XCTestCase {
    func testRepeatedHighlightsReuseBackgroundColors() {
        for theme: MarkdownEditorTheme in [.standard, .graphite] {
            let first = MarkdownSyntaxTheme.builtIn(theme)
            let second = MarkdownSyntaxTheme.builtIn(theme)
            XCTAssertEqual(first.codeBackgroundColor, second.codeBackgroundColor)
            XCTAssertEqual(first.frontmatterBackgroundColor, second.frontmatterBackgroundColor)
        }
    }

    func testExistingHighlightsFollowDrawingAppearanceWithoutRehighlighting() throws {
        try checkBackgrounds(theme: .standard, codeAlpha: 0.8, frontmatterAlpha: 0.6)
        try checkBackgrounds(theme: .graphite, codeAlpha: 0.7, frontmatterAlpha: 0.55)
    }

    private func checkBackgrounds(theme: MarkdownEditorTheme, codeAlpha: CGFloat, frontmatterAlpha: CGFloat) throws {
        let source = """
        ---
        title: Example
        ---

        Use `inline` code.

        ```swift
        print("hello")
        ```
        """
        let highlighter = MarkdownSyntaxHighlighter(theme: .builtIn(theme))
        let text = NSAttributedString(highlighter.highlight(source, fileKind: .markdown))
        for (token, alpha) in [("title", frontmatterAlpha), ("inline", codeAlpha), ("print", codeAlpha)] {
            let index = (source as NSString).range(of: token).location
            let attribute = text.attribute(.backgroundColor, at: index, effectiveRange: nil)
            let background = try XCTUnwrap(attribute as? NSColor)
            for name: NSAppearance.Name in [.aqua, .darkAqua, .aqua] {
                let appearance = try XCTUnwrap(NSAppearance(named: name))
                appearance.performAsCurrentDrawingAppearance {
                    let expected = NSColor.controlBackgroundColor.withAlphaComponent(alpha)
                    XCTAssertEqual(
                        background.usingColorSpace(.sRGB),
                        expected.usingColorSpace(.sRGB),
                        "\(theme) \(token) in \(name)"
                    )
                }
            }
        }
    }
}
