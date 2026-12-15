#if os(macOS)
    import AppKit
    import MarkdownCore
    @testable import PreviewKit
    import WebKit
    import XCTest

    /// The editing session of the shipped page in a real `WKWebView`
    /// (`docs/preview-text-editing-design.md`, gates PT6 and PT4's automated part): text
    /// typed and composed through the web view's `NSTextInputClient` becomes edits of a
    /// `DocumentSession`, and the renders that follow leave the edited block alone. The App's
    /// side is a closure that applies the range and renders, as the editor and the observer do.
    @MainActor
    final class PreviewTextEditSessionHostedTests: XCTestCase {
        private static let source = "Intro\n\n嗨🎉 **bold** world\n\nTail\n"

        func testTypedAndComposedTextBecomesSourceEditsAndTheSessionGoesOn() async throws {
            let fixture = try await PreviewTextEditHostedFixture.make(source: Self.source)
            defer { fixture.close() }
            try await fixture.pressBlock("p:nth-of-type(2)", caretInLastTextNodeAt: 6)

            fixture.insert("!")
            try await fixture.waitForSource("Intro\n\n嗨🎉 **bold** world!\n\nTail\n")
            fixture.insert(" ")
            fixture.insert("x")
            try await fixture.waitForSource("Intro\n\n嗨🎉 **bold** world! x\n\nTail\n")

            try await fixture.compose(["ㄊ", "ㄊㄞ", "ㄊㄞˊ"])
            XCTAssertEqual(
                fixture.session.text,
                "Intro\n\n嗨🎉 **bold** world! x\n\nTail\n",
                "Marked text is not in the source"
            )
            fixture.insert("臺")
            try await fixture.waitForSource("Intro\n\n嗨🎉 **bold** world! x臺\n\nTail\n")

            // Every edit was rendered, and the block is still the one being edited.
            try await fixture.waitForRenderOfCurrentSource()
            let state = try await fixture.string("""
            (() => {
              const block = document.querySelector("#preview-root p:nth-of-type(2)");
              const selection = getSelection();
              return [block.getAttribute("contenteditable"), block.textContent,
                document.activeElement === block, selection.focusNode.data, selection.focusOffset].join("|");
            })()
            """)
            XCTAssertEqual(state, "plaintext-only|嗨🎉 bold world! x臺|true| world! x臺|10")
            XCTAssertEqual(fixture.refused, 0)

            fixture.insert("北")
            try await fixture.waitForSource("Intro\n\n嗨🎉 **bold** world! x臺北\n\nTail\n")
        }

        /// A heading's `id` changes with its text, and the patch pairs elements by `id`.
        func testTypingInAHeadingKeepsTheSession() async throws {
            let fixture = try await PreviewTextEditHostedFixture.make(source: "# Title\n\nBody\n")
            defer { fixture.close() }
            try await fixture.pressBlock("h1", caretInLastTextNodeAt: 5)
            fixture.insert("s")
            try await fixture.waitForSource("# Titles\n\nBody\n")
            try await fixture.waitForRenderOfCurrentSource()
            fixture.insert("!")
            try await fixture.waitForSource("# Titles!\n\nBody\n")
            try await fixture.waitForRenderOfCurrentSource()
            let state = try await fixture.string("""
            (() => {
              const headings = document.querySelectorAll("#preview-root h1");
              const heading = headings[0];
              return [headings.length, heading.getAttribute("contenteditable"), heading.textContent, heading.id,
                document.activeElement === heading, getSelection().focusOffset].join("|");
            })()
            """)
            XCTAssertEqual(state, "1|plaintext-only|Titles!|plainsong-heading-titles|true|7")
            XCTAssertEqual(fixture.refused, 0)
        }

        func testEditingNestedItemAfterParentLosesLinesLeavesIdenticalSiblingAlone() async throws {
            let fixture = try await PreviewTextEditHostedFixture.make(source: "- a\n  b\n  c\n  - same\n- same\n")
            defer { fixture.close() }
            let selection = try await fixture.string("""
            (() => {
              const parent = document.querySelector("#preview-root li");
              parent.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0 }));
              parent.focus();
              getSelection().setBaseAndExtent(parent.firstChild, 1, parent.firstChild, 4);
              return getSelection().getRangeAt(0).toString();
            })()
            """)
            XCTAssertEqual(selection, "\nb\n")
            fixture.insert("X")
            try await fixture.waitForSource("- aXc\n  - same\n- same\n")
            try await fixture.waitForRenderOfCurrentSource()

            try await fixture.pressBlock("li li", caretInLastTextNodeAt: 4)
            fixture.insert("Z")
            try await fixture.waitForSource("- aXc\n  - sameZ\n- same\n")
            try await fixture.waitForRenderOfCurrentSource()
            XCTAssertEqual(fixture.refused, 0)
        }

        func testARenderOfAnotherChangeEndsTheSession() async throws {
            let fixture = try await PreviewTextEditHostedFixture.make(source: Self.source)
            defer { fixture.close() }
            try await fixture.pressBlock("p:nth-of-type(2)", caretInLastTextNodeAt: 6)
            fixture.insert("!")
            try await fixture.waitForSource("Intro\n\n嗨🎉 **bold** world!\n\nTail\n")

            // The editor, a reload, or undo.
            fixture.session.replaceText("Intro\n\n嗨🎉 **bold** planet\n\nTail\n")
            fixture.renderSession()
            try await fixture.wait("the page shows the other change") {
                try await fixture.string(
                    "document.querySelector('#preview-root p:nth-of-type(2)').textContent"
                ) == "嗨🎉 bold planet"
            }
            let editable = try await fixture.string("String(document.querySelector('[contenteditable]') !== null)")
            XCTAssertEqual(editable, "false")
        }

        func testTextEditingIsOffUnlessTheControllerTurnsItOn() async throws {
            let fixture = try await PreviewTextEditHostedFixture.make(source: Self.source, textEditing: false)
            defer { fixture.close() }
            let editable = try await fixture.string("""
            (() => {
              const block = document.querySelector("#preview-root p:nth-of-type(2)");
              block.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0 }));
              return String(block.hasAttribute("contenteditable"));
            })()
            """)
            XCTAssertEqual(editable, "false")
        }
    }
#endif
