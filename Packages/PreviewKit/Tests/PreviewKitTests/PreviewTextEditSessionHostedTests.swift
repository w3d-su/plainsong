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

        func testPasteWithoutReadableTextPreservesSelectionAndSource() async throws {
            let fixture = try await PreviewTextEditHostedFixture.make(source: "前🎉a😀𠀀b😀")
            defer { fixture.close() }
            try await fixture.pressBlock("p", caretInLastTextNodeAt: 4)
            let state = try await fixture.string("""
            (() => {
              const block = document.querySelector("#preview-root p");
              const text = block.firstChild;
              getSelection().setBaseAndExtent(text, 4, text, 8);
              const event = new InputEvent("beforeinput", {
                bubbles: true, cancelable: true, inputType: "insertFromPaste"
              });
              block.dispatchEvent(event);
              return [event.defaultPrevented, block.textContent, getSelection().toString()].join("|");
            })()
            """)
            XCTAssertEqual(state, "true|前🎉a😀𠀀b😀|😀𠀀")
            // A subsequent native insertion replaces the original selection in one edit.
            fixture.insert("好")
            try await fixture.waitForSource("前🎉a好b😀")
            XCTAssertEqual(fixture.undoSteps.count, 1)
            XCTAssertEqual(fixture.refused, 0)
        }

        func testPasteAndMarkedReplacementOfSupplementaryScalarsReachTheDocument() async throws {
            let fixture = try await PreviewTextEditHostedFixture.make(source: "前🎉a😀𠀀b😀")
            defer { fixture.close() }
            try await fixture.pressBlock("p", caretInLastTextNodeAt: 4)

            // Exercise the shipped paste handler and native bridge without touching the system clipboard.
            let pasted = try await fixture.string("""
            (() => {
              const block = document.querySelector("#preview-root p");
              const text = block.firstChild;
              getSelection().setBaseAndExtent(text, 4, text, 8);
              const dataTransfer = new DataTransfer();
              dataTransfer.setData("text/plain", "😁𤀀");
              // WebKit drops dataTransfer from the synthetic InputEvent constructor.
              const event = new InputEvent("beforeinput", {
                bubbles: true, cancelable: true, inputType: "insertFromPaste"
              });
              Object.defineProperty(event, "dataTransfer", { value: dataTransfer });
              block.dispatchEvent(event);
              return block.textContent;
            })()
            """)
            XCTAssertEqual(pasted, "前🎉a😁𤀀b😀")
            try await fixture.waitForSource("前🎉a😁𤀀b😀")
            try await fixture.waitForRenderOfCurrentSource()

            let selected = try await fixture.string("""
            (() => {
              const text = document.querySelector("#preview-root p").lastChild;
              getSelection().setBaseAndExtent(text, text.length - 2, text, text.length);
              return getSelection().toString();
            })()
            """)
            XCTAssertEqual(selected, "😀")
            try await fixture.compose(["ㄊ", "ㄊㄞˊ"])
            XCTAssertEqual(fixture.session.text, "前🎉a😁𤀀b😀")
            fixture.insert("😁")
            try await fixture.waitForSource("前🎉a😁𤀀b😁")
            try await fixture.waitForRenderOfCurrentSource()
            fixture.insert("!")
            try await fixture.waitForSource("前🎉a😁𤀀b😁!")
            XCTAssertEqual(fixture.undoSteps.count, 3)
            XCTAssertEqual(fixture.refused, 0)
        }

        func testBackspaceImmediatelyAfterCommittingTheFirstCompositionInAnEmptyBlock() async throws {
            let fixture = try await PreviewTextEditHostedFixture.make(source: "Hello\n")
            defer { fixture.close() }
            try await fixture.pressBlock("p", caretInLastTextNodeAt: 5)
            fixture.press(.returnKey)
            try await fixture.wait("empty paragraph") {
                try await fixture.string("""
                String(!!document.querySelector("#preview-root [contenteditable][data-text-edit-page-only]"))
                """) == "true"
            }
            try await fixture.compose(["ㄊ", "ㄊㄞˊ", "臺ㄅㄟˇ"])
            XCTAssertEqual(fixture.session.text, "Hello\n")
            fixture.insert("臺北")
            fixture.press(.backspace)
            try await fixture.waitForSource("Hello\n\n臺\n")
            try await fixture.waitForRenderOfCurrentSource()
            fixture.insert("中")
            try await fixture.waitForSource("Hello\n\n臺中\n")
            XCTAssertEqual(fixture.undoSteps, [.first, nil, nil])
            XCTAssertEqual(fixture.refused, 0)
        }

        func testRapidReenableUsesTheResubmittedRender() async throws {
            let fixture = try await PreviewTextEditHostedFixture.make(source: "Hello")
            defer { fixture.close() }
            try await fixture.pressBlock("p", caretInLastTextNodeAt: 5)
            let original = fixture.controller.previewProvenanceForTesting.renderID
            fixture.controller.setTextEditingEnabled(false)
            fixture.controller.setTextEditingEnabled(true)
            try await fixture.waitForRenderOfCurrentSource()
            XCTAssertNotEqual(fixture.controller.previewProvenanceForTesting.renderID, original)
            try await fixture.pressBlock("p", caretInLastTextNodeAt: 5)
            fixture.insert("!")
            try await fixture.waitForSource("Hello!")
            XCTAssertEqual(fixture.undoSteps.count, 1)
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
