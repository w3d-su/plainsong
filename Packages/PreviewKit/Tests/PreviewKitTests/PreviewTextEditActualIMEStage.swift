#if os(macOS)
    import AppKit
    import CoreGraphics
    import MarkdownCore
    @testable import PreviewKit
    import WebKit
    import XCTest

    /// The stage of `PreviewTextEditActualIMETests` (gate PT4): the shipped page in a key window,
    /// a document session its edits are applied to, and key events posted to the test process.
    @MainActor
    final class PreviewTextEditActualIMEStage {
        let controller: PreviewController
        let window: NSWindow
        let session: DocumentSession
        let source: String
        private(set) var edits: [PreviewTextEdit] = []
        /// What the scenario measured, for its report.
        var notes: [String] = []
        /// Whether the render of an edit waits for `releaseRender()`.
        var holdsRenders = false
        private var heldRender = false

        /// The page's second paragraph, the one every scenario types in.
        static let block = ##"document.querySelector("#preview-root p:nth-of-type(2)")"##

        private init(controller: PreviewController, window: NSWindow, source: String) {
            self.controller = controller
            self.window = window
            self.source = source
            session = DocumentSession(text: source)
        }

        static func make(source: String) async throws -> PreviewTextEditActualIMEStage {
            // High on the screen, so that the candidate window has room below the text: the
            // first window, at the bottom left, left it none above the Dock.
            let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let contentRect = NSRect(x: visible.minX + 80, y: visible.maxY - 480, width: 640, height: 360)
            let controller = try PreviewController(previewIndexURL: PreviewBundleFixture.indexURL())
            let window = NSWindow(
                contentRect: contentRect,
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = PreviewWebHostView(webView: controller.webView)
            let stage = PreviewTextEditActualIMEStage(controller: controller, window: window, source: source)
            controller.setTextEditingEnabled(true)
            controller.onTextEdited = { [unowned stage] edit, session in
                stage.edits.append(edit)
                let text = session.text as NSString
                session.replaceText(text.replacingCharacters(in: edit.range, with: edit.replacement))
                if stage.holdsRenders {
                    stage.heldRender = true
                } else {
                    stage.render()
                }
                return true
            }
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            try await stage.wait("bundle ready") { controller.isReady }
            // The page's composition, key and input events, from the document so that they are
            // all there whatever element they reach.
            _ = try await stage.string("""
            (() => {
              window.__composition = [];
              window.__input = [];
              for (const type of ["compositionstart", "compositionupdate", "compositionend"]) {
                document.addEventListener(type, (event) => window.__composition.push(
                  type + "(" + event.data + ")"), true);
              }
              const flag = (event) => (event.isComposing ? "~" : "");
              document.addEventListener("keydown", (event) => window.__input.push(event.key + flag(event)), true);
              for (const type of ["beforeinput", "input"]) {
                document.addEventListener(type, (event) => window.__input.push(
                  type + ":" + event.inputType + "(" + (event.data ?? "") + ")" + flag(event)), true);
              }
              return "";
            })()
            """)
            XCTAssertTrue(window.makeFirstResponder(controller.webView))
            stage.pump(0.4)
            return stage
        }

        /// The source back as it was, rendered, with no session and no events recorded.
        func reset() async throws {
            controller.webView.inputContext?.discardMarkedText()
            pump(0.2)
            // Escape ends the last scenario's session, so that the render writes the block again.
            _ = try await string("""
            (() => {
              document.activeElement?.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
              window.__composition = [];
              window.__input = [];
              return "";
            })()
            """)
            edits.removeAll()
            notes.removeAll()
            holdsRenders = false
            heldRender = false
            if session.text != source {
                session.replaceText(source)
            }
            render()
            try await wait("the source rendered again") { [self] in
                guard controller.scrollDeliveryState.completedRenderID
                    == controller.previewProvenanceForTesting.renderID
                else { return false }
                let shown = try await string("""
                [\(Self.block).textContent,
                  document.querySelector("#preview-root [contenteditable]") === null].join("|")
                """)
                return shown == "Hello bold world|true"
            }
        }

        func close() {
            window.orderOut(nil)
            controller.shutdownForTesting()
        }

        func render() {
            controller.render(
                DocumentTextChange(
                    text: session.text,
                    version: session.version,
                    fileKind: session.fileKind,
                    fileURL: nil
                ),
                for: session
            )
        }

        func string(_ script: String) async throws -> String {
            let value = try await PreviewHostedTestWait.javascript(script, in: controller.webView)
            return try XCTUnwrap(value as? String, script)
        }

        struct ScreenWindow: Equatable {
            let owner: String
            let layer: Int
            /// With its origin at the top left of the main display.
            let bounds: CGRect
        }

        /// The windows on screen, by window number, other than the stage's: the input method's
        /// candidate window is one, whichever process it belongs to.
        func windows() -> [Int: ScreenWindow] {
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            var windows: [Int: ScreenWindow] = [:]
            for info in list {
                guard let number = info[kCGWindowNumber as String] as? Int, number != window.windowNumber,
                      let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary)
                else { continue }
                let owner = info[kCGWindowOwnerName as String] as? String
                    ?? "\(info[kCGWindowOwnerPID as String] as? Int ?? 0)"
                let layer = info[kCGWindowLayer as String] as? Int ?? 0
                windows[number] = ScreenWindow(owner: owner, layer: layer, bounds: rect)
            }
            return windows
        }

        /// Where WebKit says the marked text is, in the coordinates of `windows()`. The
        /// input method places the candidate window from it; WKWebView answers through the
        /// asynchronous text input calls, and not the synchronous `NSTextInputClient` ones.
        func markedTextBounds() async -> CGRect? {
            typealias RangeCall = @convention(c) (AnyObject, Selector, @escaping @convention(block) (NSRange) -> Void)
                -> Void
            typealias RectCall = @convention(c) (
                AnyObject, Selector, NSRange, @escaping @convention(block) (NSRect, NSRange) -> Void
            ) -> Void
            let webView = controller.webView
            let rangeSelector = NSSelectorFromString("markedRangeWithCompletionHandler:")
            let rectSelector = NSSelectorFromString("firstRectForCharacterRange:completionHandler:")
            guard webView.responds(to: rangeSelector), webView.responds(to: rectSelector) else { return nil }
            let rangeCall = unsafeBitCast(webView.method(for: rangeSelector), to: RangeCall.self)
            let range = await withCheckedContinuation { continuation in
                rangeCall(webView, rangeSelector) { continuation.resume(returning: $0) }
            }
            guard range.location != NSNotFound else { return nil }
            let rectCall = unsafeBitCast(webView.method(for: rectSelector), to: RectCall.self)
            let rect = await withCheckedContinuation { continuation in
                rectCall(webView, rectSelector, range) { rect, _ in continuation.resume(returning: rect) }
            }
            let height = NSScreen.screens.first?.frame.height ?? 0
            return CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
        }

        /// Sends the render held back since the last edit; false when none was.
        func releaseRender() -> Bool {
            holdsRenders = false
            guard heldRender else { return false }
            heldRender = false
            render()
            return true
        }

        /// Whether `done` came to hold within `seconds`, with events pumped meanwhile: WebKit
        /// hands the marked text to the page only after the input method has had the key.
        func settle(seconds: TimeInterval = 2, until done: () async throws -> Bool) async throws -> Bool {
            let deadline = Date(timeIntervalSinceNow: seconds)
            while true {
                if try await done() {
                    return true
                }
                if Date() >= deadline {
                    return false
                }
                pump(0.1)
            }
        }

        /// The composition events the page has had, once `done` holds of them or `seconds` have
        /// passed.
        func composition(seconds: TimeInterval = 2, until done: ([String]) -> Bool = { _ in true }) async throws
            -> [String]
        {
            var events: [String] = []
            _ = try await settle(seconds: seconds) {
                let log = try await string("window.__composition.join('\\n')")
                events = log.isEmpty ? [] : log.components(separatedBy: "\n")
                return done(events)
            }
            return events
        }

        func wait(_ description: String, condition: @escaping @MainActor () async throws -> Bool) async throws {
            try await PreviewHostedTestWait.until(
                description,
                timeoutNanoseconds: 10_000_000_000,
                condition: condition
            )
        }

        func press(_ keyCode: CGKeyCode) {
            let events = CGEventSource(stateID: .hidSystemState)
            let processID = pid_t(ProcessInfo.processInfo.processIdentifier)
            CGEvent(keyboardEventSource: events, virtualKey: keyCode, keyDown: true)?.postToPid(processID)
            pump(0.08)
            CGEvent(keyboardEventSource: events, virtualKey: keyCode, keyDown: false)?.postToPid(processID)
            pump(0.4)
        }

        func pump(_ seconds: TimeInterval) {
            let deadline = Date(timeIntervalSinceNow: seconds)
            while Date() < deadline {
                if let event = NSApplication.shared.nextEvent(
                    matching: .any,
                    until: Date(timeIntervalSinceNow: 0.01),
                    inMode: .default,
                    dequeue: true
                ) {
                    NSApplication.shared.sendEvent(event)
                }
                RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
            }
        }
    }
#endif
