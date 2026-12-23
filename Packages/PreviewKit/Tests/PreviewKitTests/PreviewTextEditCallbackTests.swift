import Foundation
import MarkdownCore
@testable import PreviewKit
import XCTest

@MainActor
final class PreviewTextEditCallbackTests: XCTestCase {
    func testWriterRekeyAndFinalRenderAdvanceOnlyOneSequence() throws {
        for renderInsideWrite in [false, true] {
            let session = DocumentSession(text: "A")
            let harness = makeHarness(session)
            let controller = harness.controller
            let base = try XCTUnwrap(harness.sentRenders.last)
            controller.onTextEdited = { [unowned controller] edit, document in
                if document.version == base.version {
                    document.relocate(to: URL(fileURLWithPath: "/renamed.md"))
                    controller.render(document.currentTextChange, for: document)
                }
                document.replaceText(document.text + edit.replacement)
                if renderInsideWrite {
                    controller.render(document.currentTextChange, for: document)
                }
                return true
            }

            send(harness, base, sequence: 1)
            let rekey = try XCTUnwrap(harness.sentRenders.last)
            XCTAssertEqual(rekey.text, "A")
            XCTAssertEqual(rekey.textEdit, TextEditReference(renderID: base.renderID, sequence: 0))
            harness.complete(rekey.renderID)
            controller.render(session.currentTextChange, for: session)
            let result = try XCTUnwrap(harness.sentRenders.last)
            XCTAssertEqual(result.version, base.version + 2)
            XCTAssertEqual(result.textEdit, TextEditReference(renderID: base.renderID, sequence: 1))
            harness.complete(result.renderID)
            send(harness, base, sequence: 2)
            XCTAssertEqual(session.text, "A!!")
            controller.render(session.currentTextChange, for: session)
            XCTAssertEqual(harness.sentRenders.last?.textEdit, TextEditReference(renderID: base.renderID, sequence: 2))
        }
    }

    func testSwitchDuringCallbackLeavesTheNewDocumentInCharge() throws {
        for applied in [false, true] {
            let session = DocumentSession(text: "A")
            let other = DocumentSession(text: "B")
            let harness = makeHarness(session)
            let base = try XCTUnwrap(harness.sentRenders.last)
            let controller = harness.controller
            controller.onTextEdited = { [unowned controller] _, document in
                if applied { document.replaceText("A!") }
                controller.render(other.currentTextChange, for: other)
                return applied
            }
            send(harness, base, sequence: 1)
            let shown = try XCTUnwrap(harness.sentRenders.last)
            harness.complete(shown.renderID)
            XCTAssertEqual(harness.sentTexts, ["A", "B"])
            XCTAssertTrue(controller.textEdits.document === other)
            XCTAssertNil(controller.textEdits.chain.reference(forVersion: session.version))
            controller.onTextEdited = appendEdit
            send(harness, shown, sequence: 1)
            XCTAssertEqual(other.text, "B!")
        }
    }

    func testMalformedOldMessageCannotRefuseTheCurrentChain() throws {
        let session = DocumentSession(text: "A")
        let harness = makeHarness(session)
        let old = try XCTUnwrap(harness.sentRenders.last)
        let other = DocumentSession(text: "B")
        harness.controller.render(other.currentTextChange, for: other)
        let shown = try XCTUnwrap(harness.sentRenders.last)
        harness.complete(shown.renderID)
        send(harness, shown, sequence: 1)
        send(harness, old, sequence: 0)
        send(harness, shown, sequence: 2)
        XCTAssertEqual(other.text, "B!!")
        XCTAssertEqual(harness.sentTexts, ["A", "B"])
    }

    func testReloadStartsANewChainAndFencesTheCrashedPage() throws {
        let session = DocumentSession(text: "A")
        let harness = makeHarness(session)
        let base = try XCTUnwrap(harness.sentRenders.last)
        send(harness, base, sequence: 1)
        let controller = harness.controller
        controller.render(session.currentTextChange, for: session)
        let named = try XCTUnwrap(harness.sentRenders.last)
        XCTAssertNotNil(named.textEdit)
        harness.complete(named.renderID)
        controller.webViewWebContentProcessDidTerminate(controller.webView)
        harness.markReady()
        let restored = try XCTUnwrap(harness.sentRenders.last)
        XCTAssertGreaterThan(restored.renderID, named.renderID)
        XCTAssertNil(restored.textEdit)
        send(harness, base, sequence: 2)
        XCTAssertEqual(session.text, "A!")
        send(harness, restored, sequence: 1)
        XCTAssertEqual(session.text, "A!!")
    }

    func testReconciledRenderCannotClaimThePlannedEditEvenOnReportedSuccess() throws {
        for applied in [false, true] {
            let session = DocumentSession(text: "é")
            let harness = makeHarness(session)
            let base = try XCTUnwrap(harness.sentRenders.last)
            let controller = harness.controller
            controller.onTextEdited = { [unowned controller] _, document in
                // Canonically equal to the planned result, but a different UTF-16 source.
                document.replaceText("e\u{301}!")
                controller.render(document.currentTextChange, for: document)
                return applied
            }
            send(harness, base, sequence: 1)
            let other = try XCTUnwrap(harness.sentRenders.last)
            XCTAssertGreaterThan(other.renderID, base.renderID)
            XCTAssertNil(other.textEdit)
            XCTAssertNil(controller.textEdits.chain.reference(forVersion: session.version))
            harness.complete(other.renderID)
            XCTAssertNil(harness.sentRenders.last?.textEdit)
        }
    }

    func testOnlyExactScalarAlignedRangesReachTheWriter() throws {
        let session = DocumentSession(text: "😀e\u{301}尾")
        let harness = makeHarness(session)
        let controller = harness.controller
        controller.onTextEdited = { _, _ in
            XCTFail("Invalid edit reached the writer")
            return false
        }
        for (offset, length, expected) in [(1, 0, ""), (0, 1, "�"), (6, 0, ""), (2, 2, "é")] {
            let base = try XCTUnwrap(harness.sentRenders.last)
            controller.receive(.textEdited(TextEditedPayload(
                renderID: base.renderID, version: base.version, sequence: 1,
                offset: offset, length: length, replacement: "!", expected: expected
            )))
            let reset = try XCTUnwrap(harness.sentRenders.last)
            XCTAssertGreaterThan(reset.renderID, base.renderID)
            XCTAssertNil(reset.textEdit)
            harness.complete(reset.renderID)
        }
        // Replacing only a combining mark is a valid scalar edit within a grapheme.
        let base = try XCTUnwrap(harness.sentRenders.last)
        controller.onTextEdited = { [unowned controller] edit, document in
            document.replaceText((document.text as NSString).replacingCharacters(
                in: edit.range,
                with: edit.replacement
            ))
            controller.render(document.currentTextChange, for: document)
            return true
        }
        controller.receive(.textEdited(TextEditedPayload(
            renderID: base.renderID, version: base.version, sequence: 1,
            offset: 3, length: 1, replacement: "新", expected: "\u{301}"
        )))
        XCTAssertEqual(session.text, "😀e新尾")
        XCTAssertEqual(harness.sentRenders.last?.textEdit, TextEditReference(renderID: base.renderID, sequence: 1))
    }
}

/// Nested bridge messages and state changes during a write.
extension PreviewTextEditCallbackTests {
    func testReentrantEditsResyncOnceAfterTheOutermostWrite() throws {
        let session = DocumentSession(text: "A")
        let harness = makeHarness(session)
        let base = try XCTUnwrap(harness.sentRenders.last)
        let controller = harness.controller
        var calls = 0
        controller.onTextEdited = { [unowned self, unowned harness] edit, document in
            calls += 1
            guard calls == 1 else { return false }
            send(harness, base, sequence: 2)
            send(harness, base, sequence: 3)
            XCTAssertEqual(harness.sentTexts, ["A"])
            document.replaceText(document.text + edit.replacement)
            return true
        }
        send(harness, base, sequence: 1)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(harness.sentTexts, ["A", "A!"])
        let reset = try XCTUnwrap(harness.sentRenders.last)
        XCTAssertNil(reset.textEdit)
        harness.complete(reset.renderID)
        controller.onTextEdited = appendEdit
        send(harness, base, sequence: 2)
        XCTAssertEqual(session.text, "A!")
        XCTAssertEqual(harness.sentTexts.count, 2)
        send(harness, reset, sequence: 1)
        XCTAssertEqual(session.text, "A!!")
    }

    func testOldDocumentReentryDoesNotInvalidateCurrentEdit() throws {
        let old = DocumentSession(text: "A")
        let harness = makeHarness(old)
        let previous = try XCTUnwrap(harness.sentRenders.last)
        let session = DocumentSession(text: "B")
        let controller = harness.controller
        controller.render(session.currentTextChange, for: session)
        let shown = try XCTUnwrap(harness.sentRenders.last)
        harness.complete(shown.renderID)
        controller.onTextEdited = { [unowned self, unowned harness] edit, document in
            send(harness, previous, sequence: 1)
            return appendEdit(edit, session: document)
        }
        send(harness, shown, sequence: 1)
        send(harness, shown, sequence: 2)
        XCTAssertEqual(session.text, "B!!")
        XCTAssertEqual(harness.sentTexts, ["A", "B"])
    }

    func testDisableOrSwitchAwayAndBackRetiresTheOriginalCallback() throws {
        for disable in [true, false] {
            let session = DocumentSession(text: "A")
            let harness = makeHarness(session)
            let base = try XCTUnwrap(harness.sentRenders.last)
            let controller = harness.controller
            let other = DocumentSession(text: "B")
            controller.onTextEdited = { [unowned controller] _, document in
                if disable {
                    controller.setTextEditingEnabled(false)
                    controller.setTextEditingEnabled(true)
                } else {
                    controller.render(other.currentTextChange, for: other)
                    controller.render(document.currentTextChange, for: document)
                }
                return false
            }
            send(harness, base, sequence: 1)
            while let flight = controller.renderDispatch.inFlightRenderID {
                harness.complete(flight)
            }
            XCTAssertEqual(harness.sentTexts, disable ? ["A", "A"] : ["A", "B", "A"])
            let reset = try XCTUnwrap(harness.sentRenders.last)
            XCTAssertEqual(controller.textEdits.firstRenderID, reset.renderID)
            controller.onTextEdited = appendEdit
            send(harness, base, sequence: 1)
            XCTAssertEqual(session.text, "A")
            send(harness, reset, sequence: 1)
            XCTAssertEqual(session.text, "A!")
        }
    }

    func testRecoveryExhaustionFencesOldEditsBeforeAnotherRenderOrReady() throws {
        let session = DocumentSession(text: "A")
        let harness = makeHarness(session)
        let controller = harness.controller
        for _ in 0 ..< PreviewController.maximumConsecutiveRecoveries {
            controller.webViewWebContentProcessDidTerminate(controller.webView)
            harness.markReady()
        }
        let crashed = try XCTUnwrap(harness.sentRenders.last)
        controller.webViewWebContentProcessDidTerminate(controller.webView)
        XCTAssertNil(controller.renderDispatch.pending)
        send(harness, crashed, sequence: 1)
        XCTAssertEqual(session.text, "A")
        controller.render(session.currentTextChange, for: session)
        send(harness, crashed, sequence: 1)
        XCTAssertEqual(session.text, "A")
        harness.markReady()
        let shown = try XCTUnwrap(harness.sentRenders.last)
        XCTAssertGreaterThan(shown.renderID, crashed.renderID)
        XCTAssertNil(shown.textEdit)
        send(harness, shown, sequence: 1)
        XCTAssertEqual(session.text, "A!")
    }

    private func makeHarness(_ session: DocumentSession) -> RenderDispatchHarness {
        let harness = RenderDispatchHarness(testCase: self, recoversFromWebContentTermination: true)
        harness.markReady()
        harness.controller.setTextEditingEnabled(true)
        harness.controller.onTextEdited = appendEdit
        harness.controller.render(session.currentTextChange, for: session)
        if let shown = harness.sentRenderIDs.last { harness.complete(shown) }
        return harness
    }

    private func appendEdit(_ edit: PreviewTextEdit, session: DocumentSession) -> Bool {
        session.replaceText(session.text + edit.replacement)
        return true
    }

    private func send(_ harness: RenderDispatchHarness, _ base: RenderPayload, sequence: Int) {
        harness.controller.receive(.textEdited(TextEditedPayload(
            renderID: base.renderID, version: base.version, sequence: sequence,
            offset: sequence, length: 0, replacement: "!", expected: ""
        )))
    }
}
