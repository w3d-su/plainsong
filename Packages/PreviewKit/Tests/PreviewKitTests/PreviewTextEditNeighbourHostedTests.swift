#if os(macOS)
    import AppKit
    import MarkdownCore
    @testable import PreviewKit
    import WebKit
    import XCTest

    /// What an edit must do to the text and links around the typed text, in the shipped page and a
    /// real `WKWebView` (`docs/preview-text-editing-design.md` §2.6, §2.10).
    @MainActor
    final class PreviewTextEditNeighbourHostedTests: XCTestCase {
        /// The heading's next line has text. The paragraph Return makes above it must not take it along.
        func testDeletingTheParagraphReturnMadeKeepsTheNextLine() async throws {
            let fixture = try await PreviewTextEditHostedFixture.make(source: "# Title\nNext para\n")
            defer { fixture.close() }
            try await fixture.pressBlock("h1", caretInLastTextNodeAt: 2)
            fixture.press(.returnKey)
            try await fixture.waitForSource("# Ti\n\ntle\n\nNext para\n")
            try await fixture.waitForRenderOfCurrentSource()
            let selected = try await fixture.string("""
            (() => {
              getSelection().selectAllChildren(document.querySelector("#preview-root [contenteditable]"));
              return getSelection().toString();
            })()
            """)
            XCTAssertEqual(selected, "tle")
            fixture.press(.backspace)
            try await fixture.wait("the paragraph is gone") { !fixture.session.text.contains("tle") }
            XCTAssertTrue(fixture.session.text.hasPrefix("# Ti\n"), fixture.session.text.debugDescription)
            XCTAssertTrue(fixture.session.text.hasSuffix("\nNext para\n"), fixture.session.text.debugDescription)
            XCTAssertEqual(fixture.refused, 0)
        }

        /// A bare URL is its own target. The render that brings the new one arrives while Zhuyin
        /// composes in the link.
        func testALinkTakesItsNewTargetWithoutEndingTheComposition() async throws {
            let fixture = try await PreviewTextEditHostedFixture.make(source: "See https://example.com/ab now\n")
            defer { fixture.close() }
            // The test renders by itself, once the composition is open.
            fixture.controller.onTextEdited = { edit, session in
                session.replaceText((session.text as NSString).replacingCharacters(
                    in: edit.range,
                    with: edit.replacement
                ))
                return true
            }
            let link = "document.querySelector('#preview-root a')"
            let shown = "[\(link).textContent, \(link).getAttribute('href')].join('|')"
            try await fixture.pressBlock("p", caretInLastTextNodeAt: 0)
            _ = try await fixture.string("(getSelection().collapse(\(link).firstChild, 21), \(link).textContent)")
            fixture.insert("x")
            try await fixture.waitForSource("See https://example.com/axb now\n")

            let notFound = NSRange(location: NSNotFound, length: 0)
            fixture.input.setMarkedText("ㄊ", selectedRange: NSRange(location: 1, length: 0), replacementRange: notFound)
            try await fixture.wait("marked text in the link") {
                try await fixture.string(shown) == "https://example.com/axㄊb|https://example.com/ab"
            }
            fixture.renderSession()
            try await fixture.waitForRenderOfCurrentSource()
            let rendered = try await fixture.string(shown)
            XCTAssertEqual(rendered, "https://example.com/axㄊb|https://example.com/axb")

            // The next step replaces the marked text, so WebKit still composes.
            let end = NSRange(location: 2, length: 0)
            fixture.input.setMarkedText("ㄊㄞ", selectedRange: end, replacementRange: notFound)
            try await fixture.wait("the composition goes on") {
                try await fixture.string("\(link).textContent") == "https://example.com/axㄊㄞb"
            }
            fixture.insert("c")
            try await fixture.waitForSource("See https://example.com/axcb now\n")
            fixture.renderSession()
            try await fixture.waitForRenderOfCurrentSource()
            let committed = try await fixture.string(shown)
            XCTAssertEqual(committed, "https://example.com/axcb|https://example.com/axcb")
        }
    }
#endif
