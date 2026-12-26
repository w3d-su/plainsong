#if os(macOS)
    import AppKit
    import MarkdownCore
    @testable import PreviewKit
    import WebKit
    import XCTest

    /// The shipped page in a real `WKWebView` with text editing on, and the App's side as a
    /// closure that applies each edit's range to a `DocumentSession` and renders, as the editor
    /// and the observer do.
    @MainActor
    final class PreviewTextEditHostedFixture {
        let controller: PreviewController
        let window: NSWindow
        let session: DocumentSession
        let input: any NSTextInputClient
        private(set) var refused = 0
        /// The undo step of each edit applied, `nil` for typing (protocol 12).
        private(set) var undoSteps: [TextEditUndoStep?] = []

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

        static func make(source: String, textEditing: Bool = true) async throws -> PreviewTextEditHostedFixture {
            let controller = try PreviewController(previewIndexURL: PreviewBundleFixture.indexURL())
            let frame = NSRect(x: 0, y: 0, width: 640, height: 480)
            let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = PreviewWebHostView(webView: controller.webView)
            window.orderFrontRegardless()
            let input = try XCTUnwrap(controller.webView as? any NSTextInputClient)
            let fixture = PreviewTextEditHostedFixture(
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
                fixture.undoSteps.append(edit.undoStep)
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

        enum Key {
            case returnKey, shiftReturn, backspace
        }

        /// A key as the keyboard sends it: the web view interprets it, and the page gets its
        /// `keydown`.
        func press(_ key: Key) {
            let (code, characters): (UInt16, String) = key == .backspace ? (51, "\u{7F}") : (36, "\r")
            let flags: NSEvent.ModifierFlags = key == .shiftReturn ? [.shift] : []
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = NSEvent.keyEvent(
                    with: type,
                    location: .zero,
                    modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber,
                    context: nil,
                    characters: characters,
                    charactersIgnoringModifiers: characters,
                    isARepeat: false,
                    keyCode: code
                )
                guard let event else { return XCTFail("no key event") }
                if type == .keyDown {
                    controller.webView.keyDown(with: event)
                } else {
                    controller.webView.keyUp(with: event)
                }
            }
        }

        /// Puts the caret in the block being edited, in its own text: `offset` from the start
        /// of its last text node, or its end.
        func placeCaret(inLastTextNodeAt offset: Int? = nil) async throws {
            let placed = try await string("""
            (() => {
              const block = document.querySelector("#preview-root [contenteditable]");
              const walker = document.createTreeWalker(block, NodeFilter.SHOW_TEXT);
              let last = null;
              while (walker.nextNode()) if (walker.currentNode.data.trim() !== "") last = walker.currentNode;
              getSelection().collapse(last, \(offset.map(String.init) ?? "last.data.length"));
              return String(getSelection().focusNode === last);
            })()
            """)
            XCTAssertEqual(placed, "true")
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
#endif
