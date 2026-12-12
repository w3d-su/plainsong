#if os(macOS)
    import AppKit
    import Carbon
    import CoreGraphics
    @testable import PreviewKit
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
        private typealias Stage = PreviewTextEditActualIMEStage

        private static let source = "Intro\n\nHello **bold** world\n\nTail\n"

        /// Where a character is typed first, where the caret is when the composition starts, and
        /// the sources that may result. `%@` stands for the committed character.
        private struct Scenario {
            let name: String
            /// JavaScript expressions, with `block` in scope, for the text node and offset where
            /// `x` is typed, away from where the composition will be.
            let typedAt: (node: String, offset: String)
            /// A JavaScript expression for the caret's text node, with `block` in scope.
            let node: String
            let offset: Int
            let sources: [String]

            /// The source once `x` is typed.
            var typed: String {
                typedAt.offset == "0"
                    ? "Intro\n\nxHello **bold** world\n\nTail\n"
                    : "Intro\n\nHello **bold** worldx\n\nTail\n"
            }
        }

        private static let atStart = (node: "block.firstChild", offset: "0")
        private static let atEnd = (node: "block.lastChild", offset: "block.lastChild.length")

        private static let scenarios = [
            Scenario(name: "end of the block", typedAt: atStart, node: "block.lastChild", offset: 6,
                     sources: ["Intro\n\nxHello **bold** world%@\n\nTail\n"]),
            Scenario(name: "start of the block", typedAt: atEnd, node: "block.firstChild", offset: 0,
                     sources: ["Intro\n\n%@Hello **bold** worldx\n\nTail\n"]),
            Scenario(name: "middle of a word", typedAt: atEnd, node: "block.firstChild", offset: 3,
                     sources: ["Intro\n\nHel%@lo **bold** worldx\n\nTail\n"]),
            Scenario(name: "end of bold text", typedAt: atEnd, node: "block.querySelector('strong').firstChild",
                     offset: 4, sources: ["Intro\n\nHello **bold%@** worldx\n\nTail\n"]),
            // WebKit decides which side of the boundary the caret is on.
            Scenario(name: "just after bold text", typedAt: atEnd, node: "block.lastChild", offset: 0,
                     sources: [
                         "Intro\n\nHello **bold**%@ worldx\n\nTail\n",
                         "Intro\n\nHello **bold%@** worldx\n\nTail\n",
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
            var committed = false
            if try await begin(scenario, on: stage) {
                committed = try await compose(scenario, on: stage)
            }
            try await report(scenario, on: stage)
            if committed {
                try await expectCommitted(scenario, on: stage)
            }
        }

        /// Starts a session, types `x` away from the composition to come and holds back the
        /// render of that edit, and puts the caret where the composition starts.
        private func begin(_ scenario: Scenario, on stage: Stage) async throws -> Bool {
            stage.holdsRenders = true
            let begun = try await stage.string("""
            (() => {
              const block = \(Stage.block);
              block.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0 }));
              block.focus();
              getSelection().collapse(\(scenario.typedAt.node), \(scenario.typedAt.offset));
              const typed = new InputEvent("beforeinput", {
                inputType: "insertText", data: "x", bubbles: true, cancelable: true });
              block.dispatchEvent(typed);
              getSelection().collapse(\(scenario.node), \(scenario.offset));
              return [block.getAttribute("contenteditable"), typed.defaultPrevented].join("|");
            })()
            """)
            XCTAssertEqual(begun, "plaintext-only|true", scenario.name)
            guard try await stage.settle(until: { stage.session.text == scenario.typed }) else {
                XCTFail("\(scenario.name): the typed x did not reach the source")
                return false
            }
            stage.pump(0.4)
            return true
        }

        /// Types ㄊㄞˊ, with the held render sent in the middle, and commits it. False, with the
        /// failure recorded, when the input method did not compose it.
        private func compose(_ scenario: Scenario, on stage: Stage) async throws -> Bool {
            // Windows that open or move from here on are the input method's.
            let shown = stage.windows()
            // w, 9, 6 spell ㄊㄞˊ.
            for (index, key) in ([(13, "w"), (25, "9"), (22, "6")] as [(CGKeyCode, String)]).enumerated() {
                stage.press(key.0)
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
                if index == 1 {
                    // The render of the typed x arrives in the middle of the composition, which it
                    // must leave alone. (A render of the last version again is not sent at all.)
                    XCTAssertTrue(stage.releaseRender(), "\(scenario.name): no render was held")
                    let rendered = try await stage.settle {
                        stage.controller.scrollDeliveryState.completedRenderID
                            == stage.controller.previewProvenanceForTesting.renderID
                    }
                    XCTAssertTrue(rendered, "\(scenario.name): the held render did not complete")
                }
                let ended = try await stage.composition(seconds: 0).contains { $0.hasPrefix("compositionend") }
                XCTAssertFalse(ended, "\(scenario.name): ended early")
                XCTAssertEqual(stage.session.text, scenario.typed, "\(scenario.name): marked text is not in the source")
            }
            // Space and Return choose the candidate and commit it, a key at a time until the
            // composition ends: a Return after that is one of its own, which splits the block.
            for keyCode in [49, 36, 36] as [CGKeyCode] {
                stage.press(keyCode)
                if keyCode == 49 {
                    await checkCandidateWindow(scenario, on: stage, besides: shown)
                }
                let ended = { (events: [String]) in events.contains { $0.hasPrefix("compositionend") } }
                if try await ended(stage.composition(seconds: 1.5, until: ended)) {
                    guard try await stage.settle(until: { stage.session.text != scenario.typed }) else {
                        XCTFail("\(scenario.name): the committed character did not reach the source")
                        return false
                    }
                    return true
                }
                XCTAssertEqual(stage.session.text, scenario.typed, "\(scenario.name): marked text is not in the source")
            }
            XCTFail("\(scenario.name): the composition did not end after space, Return, Return")
            return false
        }

        /// The windows that opened or moved during the composition, the candidate window among
        /// them once the space has opened it, are to leave the marked text in view.
        private func checkCandidateWindow(
            _ scenario: Scenario,
            on stage: Stage,
            besides shown: [Int: Stage.ScreenWindow]
        ) async {
            let opened = stage.windows().filter { shown[$0.key] != $0.value }.values
            guard let text = await stage.markedTextBounds() else {
                XCTFail("\(scenario.name): WebKit gave no rect for the marked text")
                return
            }
            let windows = opened.map { "\($0.owner) layer \($0.layer) \($0.bounds)" }
            stage.notes.append(
                "marked text \(text); opened or moved by the space: "
                    + (windows.isEmpty ? "none found, so the candidate window is checked by eye only" : "\(windows)")
            )
            for window in opened where window.bounds.intersects(text) {
                XCTFail("\(scenario.name): \(window.owner)'s window \(window.bounds) covers the marked text \(text)")
            }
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
            for note in stage.notes {
                print("\(label) \(note)")
            }
        }

        private func expectCommitted(_ scenario: Scenario, on stage: Stage) async throws {
            let committed = ["台", "臺"].first { character in
                scenario.sources.contains { $0.replacingOccurrences(of: "%@", with: character) == stage.session.text }
            }
            XCTAssertNotNil(committed, "\(scenario.name): unexpected source \(Self.visible(stage.session.text))")
            XCTAssertEqual(stage.edits.map(\.replacement).first, "x", scenario.name)
            XCTAssertEqual(stage.edits.count, 2, "\(scenario.name): a composition is one source edit")
            let state = try await stage.string("""
            (() => {
              const block = \(Stage.block);
              return [block.getAttribute("contenteditable"), block.textContent.length,
                document.activeElement === block].join("|");
            })()
            """)
            XCTAssertEqual(state, "plaintext-only|18|true", scenario.name)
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
#endif
