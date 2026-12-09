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
            for scenario in Self.scenarios {
                try await run(scenario)
            }
        }

        private func run(_ scenario: Scenario) async throws {
            let stage = try await Stage.make(source: Self.source)
            defer { stage.close() }
            let editable = try await stage.string("""
            (() => {
              const block = document.querySelector("#preview-root p:nth-of-type(2)");
              block.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0 }));
              block.focus();
              getSelection().collapse(\(scenario.node), \(scenario.offset));
              window.__composition = [];
              for (const type of ["compositionstart", "compositionupdate", "compositionend"]) {
                block.addEventListener(type, (event) => window.__composition.push(type + "(" + event.data + ")"));
              }
              return String(block.getAttribute("contenteditable"));
            })()
            """)
            XCTAssertEqual(editable, "plaintext-only", scenario.name)

            // w, 9, 6 spell ㄊㄞˊ; space and Return choose and commit the candidate.
            for (index, keyCode) in ([13, 25, 22] as [CGKeyCode]).enumerated() {
                press(keyCode)
                if index == 1 {
                    // A render in the middle of the composition must leave it alone.
                    stage.render()
                }
            }
            let composing = try await stage.string("window.__composition.join(' ')")
            XCTAssertTrue(composing.contains("compositionstart"), "\(scenario.name): no composition: \(composing)")
            XCTAssertFalse(composing.contains("compositionend"), "\(scenario.name): ended early: \(composing)")
            XCTAssertEqual(stage.session.text, Self.source, "\(scenario.name): marked text is not in the source")
            // The last Return finds no composition when the candidate was committed earlier. It
            // must not write a line ending either way.
            for keyCode in [49, 36, 36] as [CGKeyCode] {
                press(keyCode)
            }
            try await stage.wait("\(scenario.name): the committed character reaches the source") {
                stage.session.text != Self.source
            }
            try await expectCommitted(scenario, on: stage)
        }

        private func expectCommitted(_ scenario: Scenario, on stage: Stage) async throws {
            let committed = ["台", "臺"].first { character in
                scenario.sources.contains { $0.replacingOccurrences(of: "%@", with: character) == stage.session.text }
            }
            XCTAssertNotNil(committed, "\(scenario.name): unexpected source \(stage.session.text.debugDescription)")
            XCTAssertEqual(stage.edits.count, 1, "\(scenario.name): a composition is one source edit")
            let log = try await stage.string("window.__composition.join(' ')")
            print("PREVIEW_TEXT_EDIT_ACTUAL_IME \(scenario.name): \(log)")
            let state = try await stage.string("""
            (() => {
              const block = document.querySelector("#preview-root p:nth-of-type(2)");
              return [block.getAttribute("contenteditable"), block.textContent.length,
                document.activeElement === block].join("|");
            })()
            """)
            XCTAssertEqual(state, "plaintext-only|17|true", scenario.name)
        }

        /// The shipped page in a key window, with a session the page's edits are applied to.
        @MainActor
        private final class Stage {
            let controller: PreviewController
            let window: NSWindow
            let session: DocumentSession
            private(set) var edits: [PreviewTextEdit] = []

            private init(controller: PreviewController, window: NSWindow, session: DocumentSession) {
                self.controller = controller
                self.window = window
                self.session = session
            }

            static func make(source: String) async throws -> Stage {
                let controller = try PreviewController(previewIndexURL: PreviewBundleFixture.indexURL())
                let window = NSWindow(
                    contentRect: NSRect(x: 80, y: 80, width: 640, height: 360),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                window.contentView = PreviewWebHostView(webView: controller.webView)
                let stage = Stage(controller: controller, window: window, session: DocumentSession(text: source))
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
                stage.render()
                try await stage.wait("first render") {
                    controller.scrollDeliveryState.completedRenderID == controller.previewProvenanceForTesting.renderID
                }
                XCTAssertTrue(window.makeFirstResponder(controller.webView))
                return stage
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

            func wait(_ description: String, condition: @escaping @MainActor () async throws -> Bool) async throws {
                try await PreviewHostedTestWait.until(
                    description,
                    timeoutNanoseconds: 10_000_000_000,
                    condition: condition
                )
            }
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

        private func press(_ keyCode: CGKeyCode) {
            let source = CGEventSource(stateID: .hidSystemState)
            let processID = pid_t(ProcessInfo.processInfo.processIdentifier)
            CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)?.postToPid(processID)
            pump(0.08)
            CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)?.postToPid(processID)
            pump(0.4)
        }

        private func pump(_ seconds: TimeInterval) {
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
