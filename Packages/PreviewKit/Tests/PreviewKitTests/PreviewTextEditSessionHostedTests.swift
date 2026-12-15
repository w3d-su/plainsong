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
            let fixture = try await Fixture.make(source: Self.source)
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
            let fixture = try await Fixture.make(source: "# Title\n\nBody\n")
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

        func testARenderOfAnotherChangeEndsTheSession() async throws {
            let fixture = try await Fixture.make(source: Self.source)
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
            let fixture = try await Fixture.make(source: Self.source, textEditing: false)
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

        @MainActor
        private final class Fixture {
            let controller: PreviewController
            let window: NSWindow
            let session: DocumentSession
            let input: any NSTextInputClient
            private(set) var refused = 0

            private init(
                controller: PreviewController,
                window: NSWindow,
                session: DocumentSession,
                input: any NSTextInputClient
            ) {
                self.controller = controller
                self.window = window
                self.session = session
                self.input = input
            }

            static func make(source: String, textEditing: Bool = true) async throws -> Fixture {
                let controller = try PreviewController(previewIndexURL: PreviewBundleFixture.indexURL())
                let frame = NSRect(x: 0, y: 0, width: 640, height: 480)
                let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = PreviewWebHostView(webView: controller.webView)
                window.orderFrontRegardless()
                let input = try XCTUnwrap(controller.webView as? any NSTextInputClient)
                let fixture = Fixture(
                    controller: controller,
                    window: window,
                    session: DocumentSession(text: source),
                    input: input
                )
                controller.setTextEditingEnabled(textEditing)
                controller.onTextEdited = { [unowned fixture] edit, session in
                    let text = session.text as NSString
                    guard NSMaxRange(edit.range) <= text.length,
                          text.substring(with: edit.range) == edit.expected
                    else {
                        fixture.refused += 1
                        return false
                    }
                    session.replaceText(text.replacingCharacters(in: edit.range, with: edit.replacement))
                    fixture.renderSession()
                    return true
                }
                try await fixture.wait("bundle ready") { controller.isReady }
                fixture.renderSession()
                try await fixture.waitForRenderOfCurrentSource()
                XCTAssertTrue(window.makeFirstResponder(controller.webView))
                return fixture
            }

            func close() {
                window.orderOut(nil)
                controller.shutdownForTesting()
            }

            func renderSession() {
                controller.render(
                    DocumentTextChange(
                        text: session.text,
                        version: session.version,
                        fileKind: session.fileKind,
                        fileURL: session.fileURL
                    ),
                    for: session
                )
            }

            /// Presses the pointer on the block, as a click does, and places the caret in its
            /// last text node.
            func pressBlock(_ selector: String, caretInLastTextNodeAt offset: Int) async throws {
                let editable = try await string("""
                (() => {
                  const block = document.querySelector("#preview-root \(selector)");
                  block.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0 }));
                  block.focus();
                  getSelection().collapse(block.lastChild, \(offset));
                  return String(block.getAttribute("contenteditable"));
                })()
                """)
                XCTAssertEqual(editable, "plaintext-only")
            }

            func insert(_ text: String) {
                input.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            }

            func compose(_ steps: [String]) async throws {
                for step in steps {
                    input.setMarkedText(
                        step,
                        selectedRange: NSRange(location: (step as NSString).length, length: 0),
                        replacementRange: NSRange(location: NSNotFound, length: 0)
                    )
                    try await wait("marked text \(step)") {
                        try await self.string("document.querySelector('[contenteditable]').textContent").hasSuffix(step)
                    }
                }
            }

            func waitForSource(_ text: String) async throws {
                try await wait("source is \(text.debugDescription), not \(session.text.debugDescription)") {
                    self.session.text == text
                }
            }

            func waitForRenderOfCurrentSource() async throws {
                try await wait("render of the current source") {
                    let provenance = self.controller.previewProvenanceForTesting
                    return provenance.version == self.session.version
                        && self.controller.scrollDeliveryState.completedRenderID == provenance.renderID
                }
            }

            func string(_ script: String) async throws -> String {
                let value = try await PreviewHostedTestWait.javascript(script, in: controller.webView)
                return try XCTUnwrap(value as? String, script)
            }

            func wait(_ description: String, condition: @escaping @MainActor () async throws -> Bool) async throws {
                try await PreviewHostedTestWait.until(
                    description,
                    timeoutNanoseconds: 10_000_000_000,
                    condition: condition
                )
            }
        }
    }
#endif
