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
