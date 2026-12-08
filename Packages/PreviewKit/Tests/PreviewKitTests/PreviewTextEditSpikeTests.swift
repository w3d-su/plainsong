#if os(macOS)
    import AppKit
    @testable import PreviewKit
    import WebKit
    import XCTest

    /// SPIKE evidence for `docs/preview-text-editing-design.md` (Spikes A and B): what WebKit
    /// does with marked text and with undo when a preview block is edited in place. The editing
    /// layer is `PreviewTextEditSpikeScript`, injected into the shipped bundle. Nothing here
    /// ships, and the marked text comes from `NSTextInputClient` calls, not from an input
    /// method's event stream.
    @MainActor
    final class PreviewTextEditSpikeTests: XCTestCase {
        private typealias Fixture = PreviewTextEditSpikeFixture

        // MARK: Spike A: marked text

        /// With the two guards the design proposes, a render that arrives during composition
        /// waits until it ends, and a render of the session's own source leaves the edited
        /// block alone. The script answers such a render without patching, which is what a
        /// patch that skips the edited block does when nothing else changed.
        func testMarkedTextAndCaretSurviveRendersWhenTheEditedBlockIsGuarded() async throws {
            let fixture = try await Fixture.make(guardsRenders: true, interceptsInput: true)
            defer { fixture.close() }

            try await fixture.compose(["ㄊ", "ㄊㄞ", "ㄊㄞˊ"])
            // The same source again, as after an edit elsewhere or a watchdog resend.
            let stale = fixture.render(Fixture.source, version: 2)
            try await fixture.wait("render deferred", script: "window.__spike.deferred?.payload.renderID === \(stale)")
            try await fixture.expectText(Fixture.paragraph + "ㄊㄞˊ")
            let stillComposing = try await fixture.bool("window.__spike.composing")
            XCTAssertTrue(stillComposing, "The deferred render must not end the composition")

            fixture.insert("臺")
            try await fixture.wait("composition committed", script: "window.__spike.edits.length === 1")
            let edits = try await fixture.recordedEdits()
            let length = (Fixture.paragraph as NSString).length
            XCTAssertEqual(edits, [PreviewTextEditSpikeEdit(offset: length, length: 0, text: "臺")])
            try await fixture.wait("deferred render answered") {
                fixture.controller.scrollDeliveryState.completedRenderID == stale
            }

            // Swift applies the edit as a UTF-16 range of the source and renders the result.
            let edited = Fixture.apply(edits[0], toParagraphOf: Fixture.source)
            XCTAssertEqual(edited, "Intro\n\n嗨🎉 world臺\n\nTail\n")
            try await fixture.evaluate("window.__spike.expectedSource = \(Fixture.literal(edited))")
            let rendered = fixture.render(edited, version: 3)
            try await fixture.wait("edited source acknowledged") {
                fixture.controller.scrollDeliveryState.completedRenderID == rendered
            }
            try await fixture.expectText(Fixture.paragraph + "臺")
            let caret = try await fixture.int("window.__spike.caret()")
            XCTAssertEqual(caret, length + 1, "The caret stays after the committed character")
            let focused = try await fixture.bool("document.activeElement === window.__spike.block")
            XCTAssertTrue(focused)

            // Typing continues in the same block without a round trip through a render.
            fixture.insert("北")
            try await fixture.wait("second edit", script: "window.__spike.edits.length === 2")
            let next = try await fixture.recordedEdits()
            XCTAssertEqual(next.last, PreviewTextEditSpikeEdit(offset: length + 1, length: 0, text: "北"))

            // Ending the session lets the next render patch the block again.
            try await fixture.evaluate("window.__spike.deactivate()")
            let final = Fixture.apply(next[1], toParagraphOf: edited).replacingOccurrences(
                of: "Tail",
                with: "Tail changed"
            )
            let finalRender = fixture.render(final, version: 4)
            try await fixture.wait("final render") {
                fixture.controller.scrollDeliveryState.completedRenderID == finalRender
            }
            let body = try await fixture.string("document.getElementById('preview-root').innerText")
            XCTAssertTrue(body.contains(Fixture.paragraph + "臺北"))
            XCTAssertTrue(body.contains("Tail changed"))
            let editable = try await fixture.bool("document.querySelector('[contenteditable]') !== null")
            XCTAssertFalse(editable, "No editing attribute outlives the session")
            try await fixture.printLog("guarded composition")
        }

        /// A patch that skips the edited block still changes the rest of the document. WebKit
        /// keeps the composition while other nodes are rewritten, inserted and removed.
        func testMarkedTextSurvivesChangesOutsideTheEditedBlock() async throws {
            let fixture = try await Fixture.make(guardsRenders: true, interceptsInput: true)
            defer { fixture.close() }

            try await fixture.compose(["ㄊ", "ㄊㄞ"])
            try await fixture.evaluate("""
            (() => {
              const root = document.getElementById("preview-root");
              const block = window.__spike.block;
              root.firstElementChild.firstChild.data = "Intro changed";
              const inserted = document.createElement("p");
              inserted.textContent = "Inserted before";
              root.insertBefore(inserted, block);
              root.lastElementChild.remove();
              block.setAttribute("data-line", "5");
              root.setAttribute("data-probe", "1");
            })()
            """)
            try await fixture.compose(["ㄊㄞˊ"])
            try await fixture.expectText(Fixture.paragraph + "ㄊㄞˊ")
            fixture.insert("臺")
            try await fixture.wait("composition committed", script: "window.__spike.edits.length === 1")
            let edits = try await fixture.recordedEdits()
            XCTAssertEqual(
                edits,
                [PreviewTextEditSpikeEdit(offset: (Fixture.paragraph as NSString).length, length: 0, text: "臺")]
            )
            try await fixture.expectText(Fixture.paragraph + "臺")
            try await fixture.printLog("composition across outside changes")
        }

        /// Control: without the guards, a render during a composition patches the edited block.
        /// The editing attribute and the marked text are removed and the composition ends. The
        /// assertions record what happens today, not what is wanted.
        func testUnguardedRendersBreakTheEditingSession() async throws {
            let fixture = try await Fixture.make(guardsRenders: false, interceptsInput: true)
            defer { fixture.close() }

            try await fixture.compose(["ㄊ", "ㄊㄞ"])
            let during = fixture.render(Fixture.source + "\nMore\n", version: 2)
            try await fixture.wait("render during composition") {
                fixture.controller.scrollDeliveryState.completedRenderID == during
            }
            let text = try await fixture.string("window.__spike.block.textContent")
            let editable = try await fixture.bool("window.__spike.block.isContentEditable")
            let composing = try await fixture.bool("window.__spike.composing")
            print("PREVIEW_TEXT_EDIT_SPIKE unguarded render during composition: text=\(text) " +
                "editable=\(editable) composing=\(composing) hasMarkedText=\(fixture.input.hasMarkedText())")
            XCTAssertFalse(editable, "morphdom removes the attribute the session added")
            XCTAssertEqual(text, Fixture.paragraph, "The marked text is gone from the block")
            try await fixture.printLog("unguarded composition")
        }

        // MARK: Spike B: undo

        /// Input the script cancels and applies itself leaves nothing in WebKit's undo stack.
        /// A composition cannot be cancelled, so its commit does register an undo action.
        func testWebKitRegistersUndoOnlyForInputTheScriptDoesNotCancel() async throws {
            let fixture = try await Fixture.make(guardsRenders: true, interceptsInput: true)
            defer { fixture.close() }
            let undoManager = try XCTUnwrap(fixture.controller.webView.undoManager)
            XCTAssertTrue(undoManager === fixture.window.undoManager, "WKWebView has no undo manager of its own")

            fixture.insert("a")
            try await fixture.wait("typed", script: "window.__spike.edits.length === 1")
            try await fixture.expectText(Fixture.paragraph + "a")
            try await Task.sleep(nanoseconds: 500_000_000)
            XCTAssertFalse(undoManager.canUndo, "Cancelled input must not reach WebKit's undo stack")

            try await fixture.compose(["ㄊ"])
            fixture.insert("臺")
            try await fixture.wait("composition committed", script: "window.__spike.edits.length === 2")
            try await fixture.wait("WebKit registers the composition it applied itself") { undoManager.canUndo }
            print("PREVIEW_TEXT_EDIT_SPIKE undo after composition commit: title=\(undoManager.undoMenuItemTitle)")
            try await fixture.printLog("intercepted typing then composition")
        }

        /// The commit of a composition can be cancelled and applied by the script, but WebKit
        /// has registered the composition by then.
        func testCancellingTheCompositionCommitStillLeavesWebKitUndo() async throws {
            let fixture = try await Fixture.make(guardsRenders: true, interceptsInput: true)
            defer { fixture.close() }
            try await fixture.evaluate("window.__spike.cancelsCompositionCommit = true")
            let undoManager = try XCTUnwrap(fixture.controller.webView.undoManager)

            try await fixture.compose(["ㄊ", "ㄊㄞ"])
            fixture.insert("臺")
            try await fixture.wait("composition committed", script: "window.__spike.edits.length === 1")
            try await fixture.expectText(Fixture.paragraph + "臺")
            try await fixture.wait("WebKit registered the composition") { undoManager.canUndo }
            try await fixture.printLog("cancelled composition commit")
        }

        /// `WKWebView` takes its undo manager from the responder chain, so a host view can hand
        /// WebKit a manager nothing else uses. `undo:` from the focused web view is not sent to
        /// that manager: the web view does not respond, and a view above it can take the action
        /// before the window does.
        func testHostViewKeepsWebKitUndoApartAndReceivesTheUndoAction() async throws {
            let webKitUndo = PreviewTextEditSpikeUndoManager()
            let fixture = try await Fixture.make(guardsRenders: true, interceptsInput: false, undoManager: webKitUndo)
            defer { fixture.close() }
            XCTAssertTrue(fixture.controller.webView.undoManager === webKitUndo)

            fixture.insert("a")
            try await fixture.wait("typed", script: "window.__spike.block.textContent.endsWith('a')")
            try await fixture.wait("WebKit registered its edit with the host's manager") { webKitUndo.canUndo }
            XCTAssertFalse(
                fixture.window.undoManager?.canUndo ?? false,
                "The window's undo stack stays free of WebKit's"
            )

            var chain: [String] = []
            var responder = fixture.window.firstResponder
            while let current = responder {
                chain.append("\(type(of: current))\(current.responds(to: Selector(("undo:"))) ? "*" : "")")
                responder = current.nextResponder
            }
            print(
                "PREVIEW_TEXT_EDIT_SPIKE undo: responder chain (* responds to undo:) \(chain.joined(separator: " > "))"
            )
            XCTAssertEqual(chain, ["WKWebView", "PreviewWebHostView", "PreviewTextEditSpikeHostView*", "NSWindow*"])
            let performed = fixture.window.firstResponder?.tryToPerform(Selector(("undo:")), with: nil) ?? false
            XCTAssertTrue(performed)
            XCTAssertEqual(fixture.host.undoActions, 1, "The host view takes undo: from the focused web view")
            // Without the host view the action ends at the window, which undoes with its own
            // manager and not with the one the responder chain supplies.
            XCTAssertTrue(fixture.window.tryToPerform(Selector(("undo:")), with: nil))
            XCTAssertEqual(webKitUndo.undoCalls, 0)
            try await fixture.expectText(Fixture.paragraph + "a")

            // What WebKit's own undo would do: it rewrites the DOM and reports historyUndo.
            webKitUndo.undo()
            try await fixture.wait(
                "WebKit undid its edit",
                script: "window.__spike.block.textContent === \(Fixture.literal(Fixture.paragraph))"
            )
            let reported = try await fixture.bool("window.__spike.log.includes('beforeinput(historyUndo)')")
            XCTAssertTrue(reported)
            try await fixture.printLog("WebKit undo")
        }
    }
#endif
