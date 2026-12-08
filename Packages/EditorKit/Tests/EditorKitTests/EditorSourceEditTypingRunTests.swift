import AppKit
@testable import EditorKit
import MarkdownCore
import SwiftUI
import XCTest

/// The edges of a source edit's range check and of a typed run's one undo step
/// (`docs/preview-text-editing-design.md` §2.7, §7 D3): ranges whose end overflows, a run
/// deleted back to nothing, writes that are not proven applied, and an undo that runs after
/// a change that registered none.
@MainActor
final class EditorSourceEditTypingRunTests: XCTestCase {
    private typealias Fixture = EditorReplaceBatchSpikeSupport.Fixture

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testARangeWhoseEndOverflowsIsRefusedWithoutReadingIt() throws {
        let fixture = try makeFixture("Hello\n")
        // `NSMaxRange` of each wraps to `Int.min`, which is not beyond the source.
        for range in [
            NSRange(location: 1 << 62, length: 1 << 62),
            NSRange(location: Int.max, length: 1),
            NSRange(location: 1, length: Int.max),
        ] {
            XCTAssertEqual(perform(fixture, range, expected: "", replacement: "!"), .refused(.rangeMismatch))
        }
        XCTAssertEqual(fixture.model.source, "Hello\n")
        XCTAssertEqual(fixture.model.writerActivations, 0)
    }

    func testDeletingBackEverythingARunTypedLeavesNoUndoStep() throws {
        let fixture = try makeFixture("Hello\n")
        XCTAssertEqual(perform(fixture, NSRange(location: 0, length: 1), expected: "H", replacement: "J"),
                       .applied(revision: 1))
        _ = perform(fixture, NSRange(location: 5, length: 0), expected: "", replacement: "ab")
        _ = perform(fixture, NSRange(location: 6, length: 1), expected: "b", replacement: "")
        XCTAssertEqual(perform(fixture, NSRange(location: 5, length: 1), expected: "a", replacement: ""),
                       .applied(revision: 4))
        XCTAssertEqual(fixture.model.source, "Jello\n")
        XCTAssertNil(fixture.coordinator.sourceEditTypingRun)

        let undoManager = try XCTUnwrap(fixture.textView.undoManager)
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "Hello\n", "One undo reaches the change before the run")
        XCTAssertFalse(undoManager.canUndo)
    }

    func testTypingAfterARunWasDeletedBackStartsAnotherRun() throws {
        let fixture = try makeFixture("Hello\n")
        _ = perform(fixture, NSRange(location: 5, length: 0), expected: "", replacement: "a")
        _ = perform(fixture, NSRange(location: 5, length: 1), expected: "a", replacement: "")
        _ = perform(fixture, NSRange(location: 5, length: 0), expected: "", replacement: "b")
        _ = perform(fixture, NSRange(location: 6, length: 0), expected: "", replacement: "c")
        XCTAssertEqual(fixture.model.source, "Hellobc\n")

        let undoManager = try XCTUnwrap(fixture.textView.undoManager)
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "Hello\n")
        XCTAssertFalse(undoManager.canUndo)
    }

    func testAWriteTheAppReconcilesStartsNoRun() throws {
        let fixture = try makeFixture("Hello\n")
        fixture.model.reconcilesPublication = { $0 + "!" }
        XCTAssertEqual(
            perform(fixture, NSRange(location: 5, length: 0), expected: "", replacement: "a"),
            .unverifiedWrite
        )
        XCTAssertEqual(fixture.model.source, "Helloa\n!")
        XCTAssertNil(fixture.coordinator.sourceEditTypingRun)
        XCTAssertFalse(fixture.textView.undoManager?.canUndo == true, "No undo action for a write not proven applied")
    }

    func testAWriteMadeWhileUndoIsNotRecordedStartsNoRun() throws {
        let fixture = try makeFixture("Hello\n")
        let undoManager = try XCTUnwrap(fixture.textView.undoManager)
        undoManager.disableUndoRegistration()
        _ = perform(fixture, NSRange(location: 5, length: 0), expected: "", replacement: "a")
        undoManager.enableUndoRegistration()
        XCTAssertNil(fixture.coordinator.sourceEditTypingRun)

        _ = perform(fixture, NSRange(location: 6, length: 0), expected: "", replacement: "b")
        XCTAssertEqual(fixture.model.source, "Helloab\n")
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "Helloa\n", "The next insertion is a run of its own, and undoable")
        XCTAssertFalse(undoManager.canUndo)
    }

    func testUndoAfterAReloadRemovesNothingTheRunDidNotType() throws {
        let fixture = try makeFixture("Hello\n")
        _ = perform(fixture, NSRange(location: 5, length: 0), expected: "", replacement: " world")
        XCTAssertEqual(fixture.model.source, "Hello world\n")

        // A Reload assigns the whole source and registers no undo.
        fixture.model.source = "0123456789abcdef\n"
        fixture.model.revision += 1
        XCTAssertTrue(try XCTUnwrap(fixture.model.sourceSynchronizer)(fixture.model.snapshot))
        XCTAssertEqual(EditorReplaceBatchSpikeSupport.viewText(in: fixture.textView), "0123456789abcdef\n")

        try XCTUnwrap(fixture.textView.undoManager).undo()
        XCTAssertEqual(EditorReplaceBatchSpikeSupport.viewText(in: fixture.textView), "0123456789abcdef\n")
        XCTAssertEqual(fixture.model.source, "0123456789abcdef\n")
    }

    func testUndoAfterAnotherDocumentIsInstalledLeavesItAlone() throws {
        let fixture = try makeFixture("Hello\n")
        _ = perform(fixture, NSRange(location: 5, length: 0), expected: "", replacement: " world")
        XCTAssertEqual(fixture.model.source, "Hello world\n")

        // The other document holds the run's text at the run's range.
        let other = EditorReplaceBatchSpikeSupport.Model(source: "Other world\n")
        MarkdownTextView(
            text: Binding(get: { other.source }, set: { other.source = $0 }),
            styledText: nil,
            selection: .constant(NSRange(location: 0, length: 0)),
            showsLineNumbers: false,
            documentIdentity: EditorDocumentIdentity(rawValue: "other"),
            documentBindingID: other.bindingID,
            documentSourceContract: other.makeContract()
        ).updateRepresentedTextView(fixture.scrollView, coordinator: fixture.coordinator)
        XCTAssertEqual(fixture.coordinator.currentDocumentIdentity, EditorDocumentIdentity(rawValue: "other"))
        XCTAssertEqual(EditorReplaceBatchSpikeSupport.viewText(in: fixture.textView), "Other world\n")

        try XCTUnwrap(fixture.textView.undoManager).undo()
        XCTAssertEqual(EditorReplaceBatchSpikeSupport.viewText(in: fixture.textView), "Other world\n")
        XCTAssertEqual(other.source, "Other world\n")
        XCTAssertEqual(fixture.model.source, "Hello world\n")
    }

    func testUndoDuringACompositionInTheEditorLeavesTheRunsText() throws {
        let fixture = try makeFixture("Hello\n")
        _ = perform(fixture, NSRange(location: 5, length: 0), expected: "", replacement: " world")
        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.textView))
        fixture.textView.setMarkedText(
            "ㄊ",
            selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: 12, length: 0)
        )
        XCTAssertTrue(fixture.textView.hasMarkedText())

        try XCTUnwrap(fixture.textView.undoManager).undo()
        XCTAssertTrue(EditorReplaceBatchSpikeSupport.viewText(in: fixture.textView).hasPrefix("Hello world\n"))
    }

    func testAnInsertionUnderWYSIWYGPresentationIsRefused() throws {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: "Hello\n", enableWYSIWYG: true)
        XCTAssertEqual(
            perform(fixture, NSRange(location: 5, length: 0), expected: "", replacement: "!"),
            .refused(.rangeNotRevealed)
        )
        XCTAssertEqual(fixture.model.source, "Hello\n")
    }

    private func makeFixture(_ source: String) throws -> Fixture {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source)
        XCTAssertTrue(fixture.window.makeFirstResponder(nil))
        return fixture
    }

    private func perform(
        _ fixture: Fixture,
        _ range: NSRange,
        expected: String,
        replacement: String
    ) -> EditorSourceEditOutcome {
        fixture.coordinator.performSourceEdit(
            EditorSourceEditRequest(
                documentIdentity: fixture.coordinator.currentDocumentIdentity,
                sourceRevision: fixture.model.revision,
                range: range,
                expected: expected,
                replacement: replacement
            ),
            authorization: .allowed(),
            in: fixture.textView
        )
    }
}
