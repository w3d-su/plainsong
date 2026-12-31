#if os(macOS)
    import AppKit
    import MarkdownCore
    @testable import PreviewKit
    import WebKit
    import XCTest

    /// One change of the edited block's text, as the spike script records it: a UTF-16 range
    /// of the block's text and its replacement.
    struct PreviewTextEditSpikeEdit: Decodable, Equatable {
        let offset: Int
        let length: Int
        let text: String
    }

    final class PreviewTextEditSpikeUndoManager: UndoManager {
        private(set) var undoCalls = 0

        override func undo() {
            undoCalls += 1
            super.undo()
        }
    }

    /// Stands where the App's preview host is in the responder chain: above the web view and
    /// below the window.
    final class PreviewTextEditSpikeHostView: NSView {
        var suppliedUndoManager: UndoManager?
        private(set) var undoActions = 0

        override var undoManager: UndoManager? {
            suppliedUndoManager ?? super.undoManager
        }

        @objc func undo(_: Any?) {
            undoActions += 1
        }
    }

    /// The shipped bundle in a window, with the spike script installed and the second
    /// paragraph of `source` being edited, the caret at its end.
    @MainActor
    struct PreviewTextEditSpikeFixture {
        static let source = "Intro\n\n嗨🎉 world\n\nTail\n"
        static let paragraph = "嗨🎉 world"

        let controller: PreviewController
        let window: NSWindow
        let host: PreviewTextEditSpikeHostView
        let input: any NSTextInputClient

        static func make(
            guardsRenders: Bool,
            interceptsInput: Bool,
            undoManager: UndoManager? = nil
        ) async throws -> PreviewTextEditSpikeFixture {
            let controller = try PreviewController(previewIndexURL: PreviewBundleFixture.indexURL())
            controller.renderWatchdogNanoseconds = 60_000_000_000
            let frame = NSRect(x: 0, y: 0, width: 640, height: 480)
            let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = PreviewTextEditSpikeHostView(frame: frame)
            host.suppliedUndoManager = undoManager
            let webHost = PreviewWebHostView(webView: controller.webView)
            webHost.frame = host.bounds
            webHost.autoresizingMask = [.width, .height]
            host.addSubview(webHost)
            window.contentView = host
            // Shown without activating the app: WebKit takes marked text in a window that is
            // not key.
            window.orderFrontRegardless()
            let input = try XCTUnwrap(controller.webView as? any NSTextInputClient, "WKWebView is a text input client")
            let fixture = PreviewTextEditSpikeFixture(controller: controller, window: window, host: host, input: input)

            try await fixture.wait("bundle ready") { controller.isReady }
            let rendered = fixture.render(source, version: 1)
            try await fixture.wait("first render") { controller.scrollDeliveryState.completedRenderID == rendered }
            XCTAssertTrue(window.makeFirstResponder(controller.webView))
            try await fixture.evaluate(PreviewTextEditSpikeScript.source)
            try await fixture.evaluate(
                "window.__spike.guardsRenders = \(guardsRenders); window.__spike.interceptsInput = \(interceptsInput)"
            )
            let active = try await fixture.bool("window.__spike.activate('p:nth-of-type(2)')")
            XCTAssertTrue(active, "The paragraph takes focus")
            try await fixture.expectText(paragraph)
            return fixture
        }

        func close() {
            window.orderOut(nil)
            controller.shutdownForTesting()
        }

        /// Submits `text` as the Markdown document and returns the render's ID.
        func render(_ text: String, version: Int) -> Int {
            controller.renderForTesting(DocumentTextChange(
                text: text,
                version: version,
                fileKind: .markdown,
                fileURL: nil
            ))
        }

        /// Marked text, one step of a composition at a time, as an input method sets it.
        func compose(_ steps: [String]) async throws {
            for step in steps {
                input.setMarkedText(
                    step,
                    selectedRange: NSRange(location: (step as NSString).length, length: 0),
                    replacementRange: NSRange(location: NSNotFound, length: 0)
                )
                try await wait(
                    "marked text \(step)",
                    script: "window.__spike.lastComposition === \(Self.literal(step))"
                )
            }
        }

        /// Typed text, or the commit of the composition in progress.
        func insert(_ text: String) {
            input.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        }

        /// `source` with `edit` applied to its edited paragraph, as Swift would apply it.
        static func apply(_ edit: PreviewTextEditSpikeEdit, toParagraphOf source: String) -> String {
            let paragraphStart = (source as NSString).range(of: paragraph).location
            return (source as NSString).replacingCharacters(
                in: NSRange(location: paragraphStart + edit.offset, length: edit.length),
                with: edit.text
            )
        }

        /// `text` as a JavaScript string literal.
        static func literal(_ text: String) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data()
            return String((String(data: data, encoding: .utf8) ?? "[\"\"]").dropFirst().dropLast())
        }

        func expectText(_ text: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            let shown = try await string("window.__spike.block.textContent")
            XCTAssertEqual(shown, text, file: file, line: line)
        }

        func recordedEdits() async throws -> [PreviewTextEditSpikeEdit] {
            let json = try await string("JSON.stringify(window.__spike.edits)")
            return try JSONDecoder().decode([PreviewTextEditSpikeEdit].self, from: Data(json.utf8))
        }

        func printLog(_ title: String) async throws {
            let log = try await string("window.__spike.log.join(' | ')")
            print("PREVIEW_TEXT_EDIT_SPIKE \(title): \(log)")
        }

        @discardableResult
        func evaluate(_ script: String) async throws -> Any? {
            try await PreviewHostedTestWait.javascript(script, in: controller.webView)
        }

        func string(_ script: String) async throws -> String {
            let value = try await evaluate(script)
            return try XCTUnwrap(value as? String, script)
        }

        func bool(_ script: String) async throws -> Bool {
            let value = try await evaluate(script)
            return try XCTUnwrap(value as? Bool, script)
        }

        func int(_ script: String) async throws -> Int {
            let value = try await evaluate(script)
            return try XCTUnwrap(value as? Int, script)
        }

        func wait(_ description: String, script: String) async throws {
            let webView = controller.webView
            try await wait(description) {
                try await PreviewHostedTestWait.javascript(script, in: webView) as? Bool == true
            }
        }

        func wait(_ description: String, condition: @escaping @MainActor () async throws -> Bool) async throws {
            try await PreviewHostedTestWait.until(description, timeoutNanoseconds: 10_000_000_000, condition: condition)
        }
    }

    enum PreviewTextEditSpikeScript {
        /// The prototype editing layer. One block is editable at a time. Input outside a
        /// composition is cancelled and applied by the script; a composition is left to WebKit
        /// and read back when it ends. Each change is recorded as a UTF-16 range of the block's
        /// text. Two guards stand in for the production render path: a render during a
        /// composition waits, and a render of the source the session expects is acknowledged
        /// without patching.
        static let source = #"""
        (() => {
          const root = document.getElementById("preview-root");
          const spike = {
            log: [], edits: [], composing: false, lastComposition: null, deferred: null,
            guardsRenders: true, interceptsInput: true, cancelsCompositionCommit: false,
            block: null, textBefore: null, expectedSource: null,
          };
          window.__spike = spike;
          const receive = window.PlainsongBridge.receive;
          const acknowledge = (message) => {
            const { renderID, version } = message.payload;
            spike.log.push("render-acknowledged");
            window.webkit.messageHandlers.bridge.postMessage({
              name: "renderComplete",
              payload: { renderID, version, blockCount: root.querySelectorAll("[data-line]").length },
            });
          };
          window.PlainsongBridge.receive = function (message) {
            if (spike.guardsRenders && message.name === "render" && spike.block) {
              if (spike.composing) {
                spike.deferred = message;
                spike.log.push("render-deferred");
                return;
              }
              if (message.payload.text === spike.expectedSource) {
                acknowledge(message);
                return;
              }
            }
            return receive.call(this, message);
          };
          spike.caret = () => {
            const selection = getSelection();
            if (!selection.rangeCount || !spike.block.contains(selection.focusNode)) return -1;
            const range = document.createRange();
            range.selectNodeContents(spike.block);
            range.setEnd(selection.focusNode, selection.focusOffset);
            return range.toString().length;
          };
          spike.activate = (selector) => {
            const block = root.querySelector(selector);
            block.setAttribute("contenteditable", "plaintext-only");
            block.focus();
            getSelection().collapse(block.firstChild, block.firstChild.data.length);
            spike.block = block;
            return document.activeElement === block;
          };
          spike.deactivate = () => {
            spike.block.removeAttribute("contenteditable");
            spike.block.blur();
            spike.block = null;
          };
          const record = (before, after) => {
            let prefix = 0;
            while (prefix < before.length && prefix < after.length && before[prefix] === after[prefix]) prefix++;
            let suffix = 0;
            while (suffix < before.length - prefix && suffix < after.length - prefix
              && before[before.length - 1 - suffix] === after[after.length - 1 - suffix]) suffix++;
            const text = after.slice(prefix, after.length - suffix);
            spike.edits.push({ offset: prefix, length: before.length - prefix - suffix, text });
          };
          root.addEventListener("compositionstart", () => {
            spike.composing = true;
            spike.textBefore = spike.block.textContent;
            spike.log.push("compositionstart");
          });
          root.addEventListener("compositionupdate", (event) => {
            spike.lastComposition = event.data;
            spike.log.push("compositionupdate(" + event.data + ")");
          });
          root.addEventListener("compositionend", (event) => {
            spike.log.push("compositionend(" + event.data + ")");
            // Read the block after WebKit has finished the commit.
            setTimeout(() => {
              const after = spike.block.textContent;
              const changed = after !== spike.textBefore;
              if (changed) record(spike.textBefore, after);
              const deferred = spike.deferred;
              spike.deferred = null;
              spike.composing = false;
              // Swift sends one render at a time, so the one that waited must be answered
              // before the render of this edit can arrive.
              if (deferred) acknowledge(deferred);
            }, 0);
          });
          root.addEventListener("beforeinput", (event) => {
            spike.log.push("beforeinput(" + event.inputType + (event.cancelable ? "" : ", not cancelable") + ")");
            if (spike.cancelsCompositionCommit && event.inputType === "insertFromComposition") {
              event.preventDefault();
              const selection = getSelection();
              const node = selection.focusNode;
              const offset = selection.focusOffset;
              node.data = node.data.slice(0, offset) + event.data + node.data.slice(offset);
              selection.collapse(node, offset + event.data.length);
              return;
            }
            if (!spike.interceptsInput || spike.composing) return;
            if (event.inputType === "historyUndo" || event.inputType === "historyRedo") {
              event.preventDefault();
              return;
            }
            if (event.inputType !== "insertText" && event.inputType !== "deleteContentBackward") return;
            const [range] = event.getTargetRanges();
            if (!range || range.startContainer !== range.endContainer || range.startContainer.nodeType !== 3) return;
            event.preventDefault();
            const node = range.startContainer;
            const before = spike.block.textContent;
            const inserted = event.data ?? "";
            node.data = node.data.slice(0, range.startOffset) + inserted + node.data.slice(range.endOffset);
            getSelection().collapse(node, range.startOffset + inserted.length);
            record(before, spike.block.textContent);
          });
          root.addEventListener("input", (event) => {
            spike.log.push("input(" + event.inputType + ")");
          });
          return true;
        })()
        """#
    }
#endif
