#if os(macOS)
    import AppKit
    import Carbon
    import CoreGraphics
    import MarkdownCore
    @testable import PreviewKit
    import WebKit
    import XCTest

    /// Gate PT4 (`docs/preview-text-editing-design.md`): the Zhuyin input method's own event
    /// stream, typed into the shipped page. Opt-in, as `WYSIWYGActualIMEEventGateTests` is: it
    /// activates the test process, selects the Zhuyin input source (and selects the previous
    /// one again when the test ends, so whichever source is current at the start does not
    /// matter), and posts key events to itself, which needs Accessibility event-posting access
    /// for the terminal that runs it.
    ///
    ///     PLAINSONG_RUN_ACTUAL_IME=1 swift test --filter PreviewTextEditActualIMETests
    @MainActor
    final class PreviewTextEditActualIMETests: XCTestCase {
        private typealias Stage = PreviewTextEditIMEStage

        private static let source = "Intro\n\nHello **bold** world\n\nTail\n"

        /// Where the caret is when the composition starts, and the sources that may result.
        /// `%@` stands for the committed character.
        private struct Scenario {
            let name: String
            /// A JavaScript expression for the caret's text node, with `block` in scope.
            let node: String
            let offset: Int
            let sources: [String]
        }

        private static let scenarios = [
            Scenario(name: "end of the block", node: "block.lastChild", offset: 6,
                     sources: ["Intro\n\nHello **bold** world%@\n\nTail\n"]),
            Scenario(name: "start of the block", node: "block.firstChild", offset: 0,
                     sources: ["Intro\n\n%@Hello **bold** world\n\nTail\n"]),
            Scenario(name: "middle of a word", node: "block.firstChild", offset: 3,
                     sources: ["Intro\n\nHel%@lo **bold** world\n\nTail\n"]),
            Scenario(name: "end of bold text", node: "block.querySelector('strong').firstChild", offset: 4,
                     sources: ["Intro\n\nHello **bold%@** world\n\nTail\n"]),
            // WebKit decides which side of the boundary the caret is on.
            Scenario(name: "just after bold text", node: "block.lastChild", offset: 0,
                     sources: [
                         "Intro\n\nHello **bold**%@ world\n\nTail\n",
                         "Intro\n\nHello **bold%@** world\n\nTail\n",
                     ]),
        ]

        func testActualZhuyinCompositionBecomesOneSourceEditWhileRendersArrive() async throws {
            guard ProcessInfo.processInfo.environment["PLAINSONG_RUN_ACTUAL_IME"] == "1" else {
                throw XCTSkip("Opt-in: PLAINSONG_RUN_ACTUAL_IME=1 opens a focused window and posts key events.")
            }
            guard CGPreflightPostEventAccess() || CGRequestPostEventAccess() else {
                throw XCTSkip(
                    "Grant Accessibility event-posting access to the terminal, reopen it, and rerun."
                )
            }
            let zhuyin = try XCTUnwrap(
                Self.enabledZhuyinInputSource(),
                "Enable the Traditional Chinese Zhuyin input source"
            )
            let original = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
            NSApplication.shared.setActivationPolicy(.regular)
            XCTAssertEqual(TISSelectInputSource(zhuyin), noErr)
            defer { TISSelectInputSource(original) }
            // One window and one web view for every scenario, as the editor's harness has. With a
            // new one for each, the first run (2026-12-12) had the input method take the first key
            // of two scenarios as a full-width letter, or as a Zhuyin symbol with no marked text.
            let stage = try await Stage.make(source: Self.source)
            defer { stage.close() }
            for scenario in Self.scenarios {
                try await run(scenario, on: stage)
            }
        }

        private func run(_ scenario: Scenario, on stage: Stage) async throws {
            try await stage.reset()
            let editable = try await stage.string("""
            (() => {
              const block = \(Stage.block);
              block.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0 }));
              block.focus();
              getSelection().collapse(\(scenario.node), \(scenario.offset));
              return String(block.getAttribute("contenteditable"));
            })()
            """)
            XCTAssertEqual(editable, "plaintext-only", scenario.name)
            stage.pump(0.4)
            let committed = try await compose(scenario, on: stage)
            try await report(scenario, on: stage)
            if committed {
                try await expectCommitted(scenario, on: stage)
            }
        }

        /// Types ㄊㄞˊ, with a render in the middle, and commits it. False, with the failure
        /// recorded, when the input method did not compose it.
        private func compose(_ scenario: Scenario, on stage: Stage) async throws -> Bool {
            // w, 9, 6 spell ㄊㄞˊ.
            for (index, key) in ([(13, "w"), (25, "9"), (22, "6")] as [(CGKeyCode, String)]).enumerated() {
                stage.press(key.0)
                if index == 1 {
                    // A render in the middle of the composition must leave it alone.
                    stage.render()
                }
                let updates = { (events: [String]) in events.filter { $0.hasPrefix("compositionupdate") } }
                let events = try await stage.composition { updates($0).count > index }
                guard events.first == "compositionstart()", updates(events).count > index else {
                    XCTFail("\(scenario.name): no marked text after \(key.1): \(events)")
                    return false
                }
                if index == 0, updates(events).first != "compositionupdate(ㄊ)" {
                    XCTFail("\(scenario.name): the input method took w as \(events), not ㄊ")
                    return false
                }
                XCTAssertFalse(events.contains { $0.hasPrefix("compositionend") }, "\(scenario.name): ended early")
                XCTAssertEqual(stage.session.text, Self.source, "\(scenario.name): marked text is not in the source")
            }
            // Space and Return choose the candidate and commit it, a key at a time until the
            // composition ends: a Return after that is one of its own, which splits the block.
            for keyCode in [49, 36, 36] as [CGKeyCode] {
                stage.press(keyCode)
                let ended = { (events: [String]) in events.contains { $0.hasPrefix("compositionend") } }
                if try await ended(stage.composition(seconds: 1.5, until: ended)) {
                    try await stage.wait("\(scenario.name): the committed character reaches the source") {
                        stage.session.text != Self.source
                    }
                    return true
                }
                XCTAssertEqual(stage.session.text, Self.source, "\(scenario.name): marked text is not in the source")
            }
            XCTFail("\(scenario.name): the composition did not end after space, Return, Return")
            return false
        }

        private func report(_ scenario: Scenario, on stage: Stage) async throws {
            let composition = try await stage.string("window.__composition.join(' ')")
            let input = try await stage.string("window.__input.join(' ')")
            let edits = stage.edits.map { edit in
                "\(edit.range.location)+\(edit.range.length)=\(Self.visible(edit.replacement))"
            }
            let label = "PREVIEW_TEXT_EDIT_ACTUAL_IME \(scenario.name)"
            print("\(label): \(composition)")
            print("\(label) input: \(input)")
            print("\(label) edits: \(edits) source: \(Self.visible(stage.session.text))")
        }

        private func expectCommitted(_ scenario: Scenario, on stage: Stage) async throws {
            let committed = ["台", "臺"].first { character in
                scenario.sources.contains { $0.replacingOccurrences(of: "%@", with: character) == stage.session.text }
            }
            XCTAssertNotNil(committed, "\(scenario.name): unexpected source \(Self.visible(stage.session.text))")
            XCTAssertEqual(stage.edits.count, 1, "\(scenario.name): a composition is one source edit")
            let state = try await stage.string("""
            (() => {
              const block = \(Stage.block);
              return [block.getAttribute("contenteditable"), block.textContent.length,
                document.activeElement === block].join("|");
            })()
            """)
            XCTAssertEqual(state, "plaintext-only|17|true", scenario.name)
        }

        /// `text` with its line endings, and the characters that print as nothing or as a
        /// space (a no-break space), spelled out.
        private static func visible(_ text: String) -> String {
            text.unicodeScalars.map { scalar -> String in
                if scalar == "\n" { return "\\n" }
                let properties = scalar.properties
                let hidden = scalar.value < 0x20 || properties.generalCategory == .format
                    || (properties.isWhitespace && scalar != " ")
                return hidden ? "\\u{\(String(scalar.value, radix: 16))}" : String(scalar)
            }.joined()
        }

        private static func enabledZhuyinInputSource() -> TISInputSource? {
            let composing: Set<String> = [
                kTISTypeKeyboardInputMode as String,
                kTISTypeKeyboardInputMethodWithoutModes as String,
                kTISTypeKeyboardInputMethodModeEnabled as String,
            ]
            let sources = TISCreateInputSourceList(nil, false).takeRetainedValue() as NSArray
            for item in sources {
                // swiftlint:disable:next force_cast
                let source = item as! TISInputSource
                let property = { (key: CFString) -> String in
                    TISGetInputSourceProperty(source, key).map {
                        Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String
                    } ?? ""
                }
                let name = property(kTISPropertyInputSourceID) + property(kTISPropertyLocalizedName)
                // The Zhuyin keyboard layout matches the name too, and never composes.
                if name.localizedCaseInsensitiveContains("zhuyin") || name.contains("注音"),
                   composing.contains(property(kTISPropertyInputSourceType))
                {
                    return source
                }
            }
            return nil
        }
    }

    /// The shipped page in a key window, with a session the page's edits are applied to.
    @MainActor
    private final class PreviewTextEditIMEStage {
        let controller: PreviewController
        let window: NSWindow
        let session: DocumentSession
        let source: String
        private(set) var edits: [PreviewTextEdit] = []

        /// The page's second paragraph, the one every scenario types in.
        static let block = ##"document.querySelector("#preview-root p:nth-of-type(2)")"##

        private init(controller: PreviewController, window: NSWindow, source: String) {
            self.controller = controller
            self.window = window
            self.source = source
            session = DocumentSession(text: source)
        }

        static func make(source: String) async throws -> PreviewTextEditIMEStage {
            let controller = try PreviewController(previewIndexURL: PreviewBundleFixture.indexURL())
            let window = NSWindow(
                contentRect: NSRect(x: 80, y: 80, width: 640, height: 360),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = PreviewWebHostView(webView: controller.webView)
            let stage = PreviewTextEditIMEStage(controller: controller, window: window, source: source)
            controller.setTextEditingEnabled(true)
            controller.onTextEdited = { [unowned stage] edit, session in
                stage.edits.append(edit)
                let text = session.text as NSString
                session.replaceText(text.replacingCharacters(in: edit.range, with: edit.replacement))
                stage.render()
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

        /// The composition events the page has had, once `done` holds of them or `seconds` have
        /// passed, with events pumped meanwhile: WebKit hands the marked text to the page only
        /// after the input method has had the key.
        func composition(seconds: TimeInterval = 2, until done: ([String]) -> Bool) async throws -> [String] {
            let deadline = Date(timeIntervalSinceNow: seconds)
            while true {
                let log = try await string("window.__composition.join('\\n')")
                let events = log.isEmpty ? [] : log.components(separatedBy: "\n")
                if done(events) || Date() >= deadline {
                    return events
                }
                pump(0.1)
            }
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
