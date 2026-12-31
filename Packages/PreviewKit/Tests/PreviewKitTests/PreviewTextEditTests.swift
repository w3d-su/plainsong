import Foundation
import MarkdownCore
@testable import PreviewKit
import XCTest

/// Text edits planned in the preview (`docs/preview-text-editing-design.md` §2.7, gate
/// PT2), driven through the bridge transport seam. The App's side is a closure that
/// applies the range to the session, as the editor's write does.
@MainActor
final class PreviewTextEditTests: XCTestCase {
    func testEditsSentBeforeAnyRenderOfThemAreAppliedInOrder() throws {
        let fixture = Fixture(testCase: self, text: "Hello")
        let base = try fixture.showDocument()

        for (index, character) in ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"].enumerated() {
            fixture.send(base, sequence: index + 1, offset: 5 + index, replacement: character)
        }
        XCTAssertEqual(fixture.session.text, "Hello1234567890")
        XCTAssertEqual(fixture.applied.count, 10)
        XCTAssertEqual(fixture.harness.sentRenders.count, 1, "No edit was refused, so nothing was rendered again")
    }

    func testRendersOfTheChainsVersionsAreNamedAfterItsEdits() throws {
        let fixture = Fixture(testCase: self, text: "Hello")
        let base = try fixture.showDocument()
        XCTAssertNil(base.textEdit, "No chain exists before the first edit")

        fixture.send(base, sequence: 1, offset: 5, replacement: "!")
        let first = try fixture.render()
        XCTAssertEqual(first.textEdit, TextEditReference(renderID: base.renderID, sequence: 1))

        fixture.send(base, sequence: 2, offset: 6, replacement: "?")
        fixture.send(base, sequence: 3, offset: 7, replacement: "…")
        let third = try fixture.render()
        XCTAssertEqual(third.text, "Hello!?…")
        XCTAssertEqual(third.textEdit, TextEditReference(renderID: base.renderID, sequence: 3))
        // The body JavaScript receives carries the name.
        let body = PreviewController.renderMessageBody(third)["payload"] as? [String: Any]
        XCTAssertEqual(body?["textEdit"] as? [String: Int], ["renderID": base.renderID, "sequence": 3])
    }

    func testARenderSubmittedDuringTheWriteIsNamedAfterTheEditBeingApplied() throws {
        let fixture = Fixture(testCase: self, text: "Hello")
        let base = try fixture.showDocument()
        fixture.rendersDuringWrite = true
        fixture.send(base, sequence: 1, offset: 5, replacement: "!")
        let first = try fixture.completeNewestRender()
        XCTAssertEqual(first.text, "Hello!")
        XCTAssertEqual(first.textEdit, TextEditReference(renderID: base.renderID, sequence: 1))

        fixture.send(base, sequence: 2, offset: 6, replacement: "?")
        let second = try fixture.completeNewestRender()
        XCTAssertEqual(second.textEdit, TextEditReference(renderID: base.renderID, sequence: 2))
        XCTAssertEqual(fixture.session.text, "Hello!?")
    }

    func testAnEditAfterAnotherChangeIsRefusedAndTheDocumentIsRenderedAgain() throws {
        let fixture = Fixture(testCase: self, text: "Hello")
        let base = try fixture.showDocument()
        fixture.send(base, sequence: 1, offset: 5, replacement: "!")

        // The editor, a reload, or undo: anything that is not this chain.
        fixture.session.replaceText("Hello! and more")
        fixture.send(base, sequence: 2, offset: 6, replacement: "?")
        XCTAssertEqual(fixture.session.text, "Hello! and more")
        XCTAssertEqual(fixture.applied.count, 1, "A refused edit never reaches the App")
        let resync = try fixture.completeNewestRender()
        XCTAssertEqual(resync.text, "Hello! and more")
        XCTAssertNil(resync.textEdit, "The render has no edit's name, which ends the preview's edits")

        // The chain stays refused, even for an edit that fits the document again.
        fixture.send(base, sequence: 3, offset: 0, replacement: "x")
        XCTAssertEqual(fixture.applied.count, 1)

        // A first edit from the new render starts a new chain.
        try fixture.send(fixture.completeNewestRender(), sequence: 1, offset: 0, replacement: "x")
        XCTAssertEqual(fixture.session.text, "xHello! and more")
    }

    func testAnEditTheAppRefusesEndsTheChain() throws {
        let fixture = Fixture(testCase: self, text: "Hello")
        let base = try fixture.showDocument()
        fixture.appRefuses = true
        fixture.send(base, sequence: 1, offset: 5, replacement: "!")
        XCTAssertEqual(fixture.session.text, "Hello")
        let resync = try fixture.completeNewestRender()
        XCTAssertNotEqual(resync.renderID, base.renderID)
        XCTAssertNil(resync.textEdit)

        fixture.appRefuses = false
        let rendersSent = fixture.harness.sentRenders.count
        fixture.send(base, sequence: 2, offset: 5, replacement: "?")
        XCTAssertEqual(fixture.session.text, "Hello", "The chain's later edits were planned on a refused one")
        XCTAssertNil(fixture.controller.renderDispatch.inFlightRenderID, "The refusal already rendered it again")
        XCTAssertEqual(fixture.harness.sentRenders.count, rendersSent)
    }

    func testAnEditFromADocumentShownEarlierIsRefused() throws {
        let fixture = Fixture(testCase: self, text: "Hello")
        let base = try fixture.showDocument()
        let other = DocumentSession(text: "Hello")
        fixture.controller.render(Fixture.change(of: other), for: other)
        _ = try fixture.completeNewestRender()
        let rendersSent = fixture.harness.sentRenders.count

        // Same text and version as the document the edit was planned on, but another one.
        fixture.send(base, sequence: 1, offset: 5, replacement: "!")
        XCTAssertEqual(other.text, "Hello")
        XCTAssertEqual(fixture.session.text, "Hello")
        XCTAssertTrue(fixture.applied.isEmpty)
        // The shown document's own render already replaced the DOM the edit was made in.
        XCTAssertNil(fixture.controller.renderDispatch.inFlightRenderID)
        XCTAssertEqual(fixture.harness.sentRenders.count, rendersSent)
    }

    func testEditsOutOfOrderOrOutOfRangeAreRefused() throws {
        let fixture = Fixture(testCase: self, text: "Hello")
        let base = try fixture.showDocument()
        fixture.send(base, sequence: 2, offset: 5, replacement: "!")
        fixture.send(
            RenderPayload(
                change: Fixture.change(of: fixture.session),
                renderID: 99,
                theme: "",
                allowRemoteImages: false
            ),
            sequence: 1,
            offset: 5,
            replacement: "!"
        )
        try fixture.send(fixture.completeNewestRender(), sequence: 1, offset: -1, replacement: "!")
        // A range whose end is past `Int.max` is refused before anything reads it.
        let newest = try fixture.completeNewestRender()
        fixture.controller.receive(.textEdited(TextEditedPayload(
            renderID: newest.renderID, version: newest.version, sequence: 1,
            offset: 1 << 62, length: 1 << 62, replacement: "!", expected: ""
        )))
        XCTAssertEqual(fixture.session.text, "Hello")
        XCTAssertTrue(fixture.applied.isEmpty)
    }

    func testAPreviewWithoutADocumentSessionAppliesNothing() {
        let fixture = Fixture(testCase: self, text: "Hello")
        fixture.harness.markReady()
        let renderID = fixture.controller.renderForTesting(Fixture.change(of: fixture.session))
        fixture.controller.receive(.textEdited(TextEditedPayload(
            renderID: renderID, version: 0, sequence: 1, offset: 5, length: 0, replacement: "!", expected: ""
        )))
        XCTAssertTrue(fixture.applied.isEmpty)
        XCTAssertEqual(fixture.harness.sentRenders.count, 1)
    }

    func testInboundBodyIsReadFieldByField() throws {
        let payload: [String: Any] = [
            "renderID": 3, "version": 7, "sequence": 2, "offset": 11, "length": 1,
            "replacement": "臺", "expected": "台", "extra": true,
        ]
        let expected = TextEditedPayload(
            renderID: 3, version: 7, sequence: 2, offset: 11, length: 1, replacement: "臺", expected: "台"
        )
        XCTAssertEqual(
            BridgeMessage(inboundBridgeBody: ["name": "textEdited", "payload": payload]),
            .textEdited(expected)
        )
        for (key, value) in [("offset", true as Any), ("length", 1.5), ("replacement", 1), ("expected", NSNull())] {
            var malformed = payload
            malformed[key] = value
            XCTAssertNil(BridgeMessage(inboundBridgeBody: ["name": "textEdited", "payload": malformed]), key)
        }
        let data = try JSONEncoder().encode(BridgeMessage.textEdited(expected))
        XCTAssertEqual(try JSONDecoder().decode(BridgeMessage.self, from: data), .textEdited(expected))
    }

    /// Protocol 12: an edit made by Return, Shift-Return or Backspace names its undo step.
    func testInboundUndoStepIsReadAndAnUnknownOneRefusesTheEdit() throws {
        let payload: [String: Any] = [
            "renderID": 3, "version": 7, "sequence": 2, "offset": 5, "length": 0,
            "replacement": "\n\n", "expected": "",
        ]
        for (value, step) in [("own", TextEditUndoStep.own), ("first", .first)] {
            var named = payload
            named["undoStep"] = value
            let expected = TextEditedPayload(
                renderID: 3, version: 7, sequence: 2, offset: 5, length: 0, replacement: "\n\n", expected: "",
                undoStep: step
            )
            XCTAssertEqual(
                BridgeMessage(inboundBridgeBody: ["name": "textEdited", "payload": named]),
                .textEdited(expected)
            )
            let data = try JSONEncoder().encode(BridgeMessage.textEdited(expected))
            XCTAssertEqual(try JSONDecoder().decode(BridgeMessage.self, from: data), .textEdited(expected))
        }
        var typing = payload
        typing["undoStep"] = NSNull()
        guard case let .textEdited(read) = BridgeMessage(inboundBridgeBody: ["name": "textEdited", "payload": typing])
        else {
            return XCTFail("a null step is typing")
        }
        XCTAssertNil(read.undoStep)
        for value in ["typing", 1 as Any, true] {
            var unknown = payload
            unknown["undoStep"] = value
            XCTAssertNil(BridgeMessage(inboundBridgeBody: ["name": "textEdited", "payload": unknown]), "\(value)")
        }
    }

    func testTheUndoStepReachesTheApp() throws {
        let fixture = Fixture(testCase: self, text: "Hello")
        let base = try fixture.showDocument()
        fixture.send(base, sequence: 1, offset: 5, replacement: "a")
        fixture.controller.receive(.textEdited(TextEditedPayload(
            renderID: base.renderID, version: base.version, sequence: 2, offset: 6, length: 0,
            replacement: "\n\n", expected: "", undoStep: .own
        )))
        XCTAssertEqual(fixture.session.text, "Helloa\n\n")
        XCTAssertEqual(fixture.applied.map(\.undoStep), [nil, .own])
    }

    @MainActor
    private final class Fixture {
        let harness: RenderDispatchHarness
        let session: DocumentSession
        var appRefuses = false
        /// Renders from inside the write, before the controller sees it return.
        var rendersDuringWrite = false
        private(set) var applied: [PreviewTextEdit] = []

        var controller: PreviewController {
            harness.controller
        }

        init(testCase: XCTestCase, text: String, textEditing: Bool = true) {
            harness = RenderDispatchHarness(testCase: testCase)
            session = DocumentSession(text: text)
            if textEditing {
                controller.setTextEditingEnabled(true)
            }
            controller.onTextEdited = { [unowned self] edit, session in
                guard !appRefuses else { return false }
                applied.append(edit)
                session.replaceText((session.text as NSString).replacingCharacters(
                    in: edit.range,
                    with: edit.replacement
                ))
                if rendersDuringWrite {
                    controller.render(Self.change(of: session), for: session)
                }
                return true
            }
        }

        static func change(of session: DocumentSession) -> DocumentTextChange {
            DocumentTextChange(
                text: session.text,
                version: session.version,
                fileKind: session.fileKind,
                fileURL: session.fileURL
            )
        }

        /// The first render of the session, completed.
        func showDocument() throws -> RenderPayload {
            harness.markReady()
            return try render()
        }

        /// Renders the session's text as the App does after a change, and completes it.
        func render() throws -> RenderPayload {
            controller.render(Self.change(of: session), for: session)
            return try completeNewestRender()
        }

        /// Completes renders until the newest one submitted has been sent and completed.
        func completeNewestRender() throws -> RenderPayload {
            while let inFlight = controller.renderDispatch.inFlightRenderID {
                harness.complete(inFlight)
            }
            return try XCTUnwrap(harness.sentRenders.last)
        }

        func send(_ base: RenderPayload, sequence: Int, offset: Int, replacement: String) {
            controller.receive(.textEdited(TextEditedPayload(
                renderID: base.renderID,
                version: base.version,
                sequence: sequence,
                offset: offset,
                length: 0,
                replacement: replacement,
                expected: ""
            )))
        }
    }
}

extension PreviewTextEditTests {
    func testDisabledEditingIgnoresValidEditsBeforeAndDuringAChain() throws {
        let fixture = Fixture(testCase: self, text: "Hello", textEditing: false)
        let base = try fixture.showDocument()
        XCTAssertFalse(fixture.controller.allowsTextEditing)
        fixture.send(base, sequence: 1, offset: 5, replacement: "?")
        XCTAssertTrue(fixture.applied.isEmpty)
        XCTAssertEqual(fixture.session.text, "Hello")
        XCTAssertEqual(fixture.session.version, base.version)

        fixture.controller.setTextEditingEnabled(true)
        fixture.send(base, sequence: 1, offset: 5, replacement: "!")
        XCTAssertEqual(fixture.session.text, "Hello!")
        fixture.controller.setTextEditingEnabled(false)
        fixture.send(base, sequence: 2, offset: 6, replacement: "?")
        XCTAssertEqual(fixture.applied.count, 1)
        XCTAssertEqual(fixture.session.text, "Hello!")
        let reset = try fixture.completeNewestRender()
        XCTAssertEqual(fixture.harness.sentRenders.count, 2)
        XCTAssertEqual(reset.text, "Hello!")
        XCTAssertNil(reset.textEdit)
        XCTAssertFalse(reset.textEditing)
        fixture.controller.setTextEditingEnabled(true)
        fixture.send(base, sequence: 2, offset: 6, replacement: "?")
        XCTAssertEqual(fixture.session.text, "Hello!")
        fixture.send(reset, sequence: 1, offset: 6, replacement: "Z")
        XCTAssertEqual(fixture.session.text, "Hello!Z")
    }

    func testDisableFencesTheOldRenderEvenWhenNoEditHasBeenAccepted() throws {
        let fixture = Fixture(testCase: self, text: "Hello")
        let base = try fixture.showDocument()
        fixture.controller.setTextEditingEnabled(false)
        fixture.controller.setTextEditingEnabled(false)
        fixture.controller.setTextEditingEnabled(true)
        fixture.send(base, sequence: 1, offset: 5, replacement: "?")
        XCTAssertTrue(fixture.applied.isEmpty)
        let reset = try fixture.completeNewestRender()
        XCTAssertEqual(fixture.harness.sentRenders.count, 2)
        XCTAssertEqual(reset.text, "Hello")
        XCTAssertNil(reset.textEdit)
        fixture.send(reset, sequence: 1, offset: 5, replacement: "!")
        XCTAssertEqual(fixture.session.text, "Hello!")
    }

    /// The document changed before the first edit arrived, the App refused it, or it never
    /// arrived: in each case the edits queued after it find the chain refused.
    func testAChainRefusedAtItsFirstEditRendersTheDocumentAgainOnce() throws {
        for (name, sequences) in [("changed", 1 ... 5), ("refused by the App", 1 ... 5), ("missing", 2 ... 5)] {
            let fixture = Fixture(testCase: self, text: "Hello")
            let base = try fixture.showDocument()
            if name == "changed" {
                fixture.session.replaceText("Changed")
            }
            fixture.appRefuses = name == "refused by the App"
            let text = fixture.session.text
            for sequence in sequences {
                fixture.send(base, sequence: sequence, offset: sequence - 1, replacement: "x")
            }
            XCTAssertEqual(fixture.session.text, text, name)
            let resync = try fixture.completeNewestRender()
            XCTAssertEqual(resync.renderID, base.renderID + 1, "\(name): rendered again once")
            XCTAssertNil(resync.textEdit, name)

            // The preview's next chain, from that render, is a new one.
            fixture.appRefuses = false
            fixture.send(resync, sequence: 1, offset: 0, replacement: "x")
            XCTAssertEqual(fixture.session.text, "x" + text, name)
        }
    }

    func testAChainRefusedAtItsFirstEditAfterAnAppliedChainRendersTheDocumentAgainOnce() throws {
        let fixture = Fixture(testCase: self, text: "Hello")
        try fixture.send(fixture.showDocument(), sequence: 1, offset: 5, replacement: "!")
        fixture.session.replaceText("Changed")
        let shown = try fixture.render()
        fixture.session.replaceText("Changed again")
        for sequence in 1 ... 5 {
            fixture.send(shown, sequence: sequence, offset: sequence - 1, replacement: "x")
        }
        XCTAssertEqual(fixture.session.text, "Changed again")
        XCTAssertEqual(try fixture.completeNewestRender().renderID, shown.renderID + 1)
    }

    /// Input finished just before a render the preview's edits did not make is sent as an
    /// edit of the render before it. It applies when only a setting changed.
    func testAFirstEditFromTheRenderBeforeASettingChangedIsApplied() throws {
        let fixture = Fixture(testCase: self, text: "Hello")
        let base = try fixture.showDocument()
        fixture.controller.setLineBreaks(.preserve)
        let changed = try fixture.render()
        XCTAssertGreaterThan(changed.renderID, base.renderID)
        XCTAssertEqual(changed.version, base.version)
        XCTAssertNil(changed.textEdit)
        fixture.send(base, sequence: 1, offset: 5, replacement: "臺")
        XCTAssertEqual(fixture.session.text, "Hello臺")
    }
}
