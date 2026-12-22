#if os(macOS)
    import AppKit
    @testable import PreviewKit
    import XCTest

    /// Return, Shift-Return and Backspace from the keyboard in the shipped page in a real
    /// `WKWebView` (`docs/preview-text-editing-design.md` §2.10, gate PT13): WebKit's own key
    /// events reach the page's handling, each structure edit is one source edit with an undo
    /// step of its own, and the renders that follow leave the block being edited alone.
    @MainActor
    final class PreviewTextEditStructureHostedTests: XCTestCase {
        func testReturnSplitsAndStartsBlocksAndShiftReturnBreaksTheLine() async throws {
            let fixture = try await PreviewTextEditHostedFixture.make(source: "Helloworld\n\nTail\n")
            defer { fixture.close() }
            try await fixture.pressBlock("p:nth-of-type(1)", caretInLastTextNodeAt: 5)

            fixture.press(.returnKey)
            try await fixture.waitForSource("Hello\n\nworld\n\nTail\n")
            try await fixture.waitForRenderOfCurrentSource()
            fixture.insert("!")
            try await fixture.waitForSource("Hello\n\n!world\n\nTail\n")

            fixture.press(.shiftReturn)
            try await fixture.waitForSource("Hello\n\n!\\\nworld\n\nTail\n")
            try await fixture.waitForRenderOfCurrentSource()

            // At the end of the text Return writes nothing: the empty paragraph's first text
            // writes it.
            try await fixture.placeCaret()
            fixture.press(.returnKey)
            try await fixture.wait("an empty paragraph") {
                try await fixture.string("""
                String(document.querySelector("#preview-root [contenteditable]")
                  .hasAttribute("data-text-edit-page-only"))
                """) == "true"
            }
            fixture.insert("x")
            try await fixture.waitForSource("Hello\n\n!\\\nworld\n\nx\n\nTail\n")
            fixture.insert("y")
            try await fixture.waitForSource("Hello\n\n!\\\nworld\n\nxy\n\nTail\n")
            try await fixture.waitForRenderOfCurrentSource()

            XCTAssertEqual(fixture.undoSteps, [.own, nil, .own, .first, nil])
            XCTAssertEqual(fixture.refused, 0)
            let state = try await fixture.string("""
            (() => {
              const blocks = Array.from(document.querySelectorAll("#preview-root p"));
              const block = document.querySelector("#preview-root [contenteditable]");
              return [blocks.map((p) => p.textContent).join("/"), blocks.indexOf(block),
                block.getAttribute("data-line"), document.activeElement === block].join("|");
            })()
            """)
            XCTAssertEqual(state, "Hello/!\nworld/xy/Tail|2|6|true")
        }

        func testBackspaceJoinsAndRemovesBlocks() async throws {
            let fixture = try await PreviewTextEditHostedFixture.make(source: "# One\n\nTwo\n\nX\n")
            defer { fixture.close() }
            // At the start of a paragraph: it joins the heading before it.
            try await fixture.pressBlock("p:nth-of-type(1)", caretInLastTextNodeAt: 0)
            fixture.press(.backspace)
            try await fixture.waitForSource("# OneTwo\n\nX\n")
            try await fixture.waitForRenderOfCurrentSource()
            fixture.insert("-")
            try await fixture.waitForSource("# One-Two\n\nX\n")
            try await fixture.waitForRenderOfCurrentSource()

            // A paragraph's last character takes it from the source, and Backspace in the
            // empty block it leaves takes it from the page.
            try await fixture.pressBlock("p", caretInLastTextNodeAt: 1)
            fixture.press(.backspace)
            try await fixture.waitForSource("# One-Two\n")
            try await fixture.waitForRenderOfCurrentSource()
            fixture.press(.backspace)
            try await fixture.wait("the caret at the end of the heading") {
                try await fixture.string("""
                (() => {
                  const block = document.querySelector("#preview-root [contenteditable]");
                  const selection = getSelection();
                  const before = document.createRange();
                  before.setStart(block, 0);
                  before.setEnd(selection.focusNode, selection.focusOffset);
                  const paragraphs = document.querySelectorAll("#preview-root p").length;
                  return [block.tagName, paragraphs, before.toString().length].join("|");
                })()
                """) == "H1|0|7"
            }
            XCTAssertEqual(fixture.session.text, "# One-Two\n")
            XCTAssertEqual(fixture.undoSteps, [.own, nil, .own])
            XCTAssertEqual(fixture.refused, 0)
        }

        /// The only paragraph of a document or a block quote: the render has no element for it
        /// once its text is gone, and it stays for its next text. The document starts with
        /// U+FEFF, which the source keeps and the page does not show.
        func testTheOnlyParagraphLeftWithoutTextStaysAndIsWrittenAgain() async throws {
            for (prefix, rest) in [("\u{FEFF}", "\n"), ("\u{FEFF}> ", "\n\nTail\n")] {
                let fixture = try await PreviewTextEditHostedFixture.make(source: prefix + "H" + rest)
                defer { fixture.close() }
                try await fixture.pressBlock("p", caretInLastTextNodeAt: 1)
                fixture.press(.backspace)
                try await fixture.waitForSource(prefix + rest)
                try await fixture.waitForRenderOfCurrentSource()
                let state = try await fixture.string("""
                (() => {
                  const block = document.querySelector("#preview-root [contenteditable]");
                  return [block?.tagName, block?.hasAttribute("data-text-edit-page-only"),
                    document.activeElement === block].join("|");
                })()
                """)
                XCTAssertEqual(state, "P|true|true")
                fixture.insert("x")
                try await fixture.waitForSource(prefix + "x" + rest)
                try await fixture.waitForRenderOfCurrentSource()
                fixture.insert("y")
                try await fixture.waitForSource(prefix + "xy" + rest)
                try await fixture.waitForRenderOfCurrentSource()
                XCTAssertEqual(fixture.undoSteps, [.own, .first, nil])

                // Emptied again, Backspace takes it from the page and writes nothing.
                fixture.press(.backspace)
                fixture.press(.backspace)
                try await fixture.waitForSource(prefix + rest)
                fixture.press(.backspace)
                try await fixture.wait("the empty paragraph to go") {
                    try await fixture.string("""
                    String(document.querySelector("#preview-root [data-text-edit-page-only]") === null)
                    """) == "true"
                }
                XCTAssertEqual(fixture.session.text, prefix + rest)
                XCTAssertEqual(fixture.refused, 0)
            }
        }

        func testReturnAndBackspaceInADocumentThatStartsWithAByteOrderMark() async throws {
            let fixture = try await PreviewTextEditHostedFixture.make(source: "\u{FEFF}Hello\n\nWorld\n")
            defer { fixture.close() }
            try await fixture.pressBlock("p:nth-of-type(2)", caretInLastTextNodeAt: 0)
            fixture.press(.backspace)
            try await fixture.waitForSource("\u{FEFF}HelloWorld\n")
            try await fixture.waitForRenderOfCurrentSource()
            fixture.press(.returnKey)
            try await fixture.waitForSource("\u{FEFF}Hello\n\nWorld\n")
            try await fixture.waitForRenderOfCurrentSource()
            fixture.insert("!")
            try await fixture.waitForSource("\u{FEFF}Hello\n\n!World\n")
            XCTAssertEqual(fixture.undoSteps, [.own, .own, nil])
            XCTAssertEqual(fixture.refused, 0)
        }

        /// The renders after Return keep the caret in the block being edited: with the empty
        /// block Return at the start shows before it, and after a heading's split, which
        /// changes the heading's anchor.
        func testRendersAfterReturnKeepTheCaret() async throws {
            let fixture = try await PreviewTextEditHostedFixture.make(source: "# Title\n\nBee\n")
            defer { fixture.close() }
            try await fixture.pressBlock("p", caretInLastTextNodeAt: 0)
            fixture.press(.returnKey)
            fixture.insert("z")
            try await fixture.waitForSource("# Title\n\nzBee\n")
            try await fixture.waitForRenderOfCurrentSource()
            let state = try await fixture.string("""
            (() => {
              const block = document.querySelector("#preview-root [contenteditable]");
              return [block.textContent, block.previousElementSibling.hasAttribute("data-text-edit-page-only"),
                document.activeElement === block, block.contains(getSelection().focusNode)].join("|");
            })()
            """)
            XCTAssertEqual(state, "zBee|true|true|true")
            fixture.insert("!")
            try await fixture.waitForSource("# Title\n\nz!Bee\n")

            try await fixture.pressBlock("h1", caretInLastTextNodeAt: 2)
            fixture.press(.returnKey)
            try await fixture.waitForSource("# Ti\n\ntle\n\nz!Bee\n")
            try await fixture.waitForRenderOfCurrentSource()
            fixture.insert("?")
            try await fixture.waitForSource("# Ti\n\n?tle\n\nz!Bee\n")
            XCTAssertEqual(fixture.undoSteps, [nil, nil, .own, nil])
            XCTAssertEqual(fixture.refused, 0)
        }
    }
#endif
