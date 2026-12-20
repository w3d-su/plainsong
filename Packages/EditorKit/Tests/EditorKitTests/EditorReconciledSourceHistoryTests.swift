import AppKit
@testable import EditorKit
import XCTest

@MainActor
final class EditorReconciledSourceHistoryTests: XCTestCase {
    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testReconciledPublicationDiscardsOldAndInFlightUndoRanges() throws {
        let fixture = try makeEditedFixture()
        fixture.model.reconcilesPublication = { "peer 🖋 " + $0 }
        fixture.textView.insertText("T", replacementRange: NSRange(location: 4, length: 1))
        fixture.model.reconcilesPublication = nil

        try assertFreshHistory(in: fixture, restored: "peer 🖋 One Two")
    }

    func testReconciledPublicationMatchingTheNativeTextKeepsValidUndoRanges() throws {
        let fixture = try makeEditedFixture()
        fixture.model.reconcilesPublication = { $0 }
        fixture.textView.insertText("T", replacementRange: NSRange(location: 4, length: 1))
        fixture.model.reconcilesPublication = nil

        XCTAssertNil(try previewTarget(in: fixture))
        let history = try XCTUnwrap(fixture.textView.undoManager)
        history.undo()
        XCTAssertEqual(fixture.model.source, "One two")
        history.undo()
        XCTAssertEqual(fixture.model.source, "one two")
        XCTAssertFalse(history.canUndo)
    }

    func testRejectedMarkedTextCommitDiscardsHistoryWhenAnotherWriterChangedSource() throws {
        let fixture = try makeEditedFixture()
        let view = fixture.textView
        view.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: 4, length: 1))
        XCTAssertTrue(view.hasMarkedText())
        fixture.model.source = "peer 🖋 One two"
        fixture.model.revision += 1
        fixture.model.rejectsPublications = true
        view.insertText("中", replacementRange: .notFound)
        fixture.model.rejectsPublications = false

        XCTAssertEqual(fixture.model.publications.last, "One 中wo")
        try assertFreshHistory(in: fixture, restored: "peer 🖋 One two")
    }

    func testRejectedPublicationWithoutReplacementRevokesPreviewTarget() throws {
        let fixture = try makeEditedFixture()
        fixture.model.rejectsPublications = true
        fixture.coordinator.isNativeSourceSynchronized = false
        XCTAssertFalse(fixture.coordinator.syncTextFromTextViewIfNeeded(fixture.textView))

        XCTAssertNil(try previewTarget(in: fixture))
        XCTAssertTrue(fixture.textView.undoManager?.canUndo == true)
    }

    func testRejectedKeyEventDoesNotCoalesceIntoTheNextEdit() throws {
        let fixture = try makeEditedFixture()
        let view = fixture.textView
        view.textSelection = NSRange(location: 7, length: 0)
        fixture.model.rejectsPublications = true
        try typeX(in: fixture)
        fixture.model.rejectsPublications = false

        XCTAssertEqual(fixture.model.publications.last, "One twox")
        try assertFreshHistory(in: fixture, restored: "One two")
    }

    func testReconciliationStopsTheRemainingEditsInACoalescedUndoOrRedo() throws {
        for redo in [false, true] {
            let fixture = try makeEditedFixture()
            let history = try XCTUnwrap(fixture.textView.undoManager)
            fixture.textView.textSelection = NSRange(location: 7, length: 0)
            try typeX(in: fixture)
            try typeX(in: fixture)
            XCTAssertEqual(fixture.model.source, "One twoxx")
            if redo {
                history.undo()
                XCTAssertEqual(fixture.model.source, "One two")
            }
            let before = fixture.model.publications.count
            fixture.model.reconcilesPublication = { "other " + $0 }
            if redo {
                history.redo()
            } else {
                history.undo()
            }
            fixture.model.reconcilesPublication = nil

            XCTAssertEqual(fixture.model.publications.count, before + 1)
            try assertFreshHistory(in: fixture, restored: "other One twox")
        }
    }

    func testRejectedUndoAndRedoDoNotLeaveInverseActions() throws {
        for redo in [false, true] {
            let fixture = try makeEditedFixture()
            let history = try XCTUnwrap(fixture.textView.undoManager)
            if redo { history.undo() }
            let restored = fixture.model.source
            fixture.model.rejectsPublications = true
            if redo {
                history.redo()
            } else {
                history.undo()
            }
            fixture.model.rejectsPublications = false

            try assertFreshHistory(in: fixture, restored: restored)
        }
    }

    func testReconciliationWhileUndoRegistrationIsDisabledDoesNotConsumeTheNextEdit() throws {
        let fixture = try makeEditedFixture()
        let history = try XCTUnwrap(fixture.textView.undoManager)
        history.beginUndoGrouping()
        EditorReplaceBatchSelectionUndo(textView: fixture.textView).register(
            priorSelection: NSRange(location: 0, length: 1), postSelection: fixture.textView.selectedRange()
        )
        history.endUndoGrouping()
        history.disableUndoRegistration()
        fixture.model.reconcilesPublication = { "peer 🖋 " + $0 }
        fixture.textView.insertText("T", replacementRange: NSRange(location: 4, length: 1))
        fixture.model.reconcilesPublication = nil
        XCTAssertFalse(history.isUndoRegistrationEnabled)
        if !history.isUndoRegistrationEnabled { history.enableUndoRegistration() }

        try assertFreshHistory(in: fixture, restored: "peer 🖋 One Two")
    }

    func testReconciledBatchClearsTheSelectionAndNativeActionsTogether() async throws {
        let ready = try await EditorReplaceSingleSupport.makeReady(source: "one one", pattern: "one")
        let prepared = try EditorReplaceBatchProductSupport.prepare(ready, replacement: "ONE")
        ready.fixture.model.reconcilesPublication = { "peer 🖋 " + $0 }
        let outcome = EditorReplaceBatchProductSupport.perform(ready, replacement: "ONE", prepared: prepared)
        ready.fixture.model.reconcilesPublication = nil
        XCTAssertEqual(outcome, .unverifiedWrite)
        ready.fixture.textView.setAccessibilityIdentifier(EditorAccessibility.textViewIdentifier)
        try assertFreshHistory(in: ready.fixture, restored: "peer 🖋 ONE ONE")
    }

    func testWriterSynchronizationAndRefusalDiscardBothUndoAndRedoOnRestore() throws {
        for rejected in [false, true] {
            let fixture = try makeEditedFixture()
            let view = fixture.textView
            let history = try XCTUnwrap(view.undoManager)
            view.insertText("T", replacementRange: NSRange(location: 4, length: 1))
            history.undo()
            XCTAssertTrue(history.canUndo)
            XCTAssertTrue(history.canRedo)
            fixture.model.source = "peer 🖋 One two"
            fixture.model.revision += 1
            fixture.model.rejectsWriterActivations = rejected
            XCTAssertFalse(fixture.coordinator.preflightTextMutation(in: view))
            fixture.model.rejectsWriterActivations = false

            try assertFreshHistory(in: fixture, restored: "peer 🖋 One two")
        }
    }

    private func typeX(in fixture: EditorReplaceBatchSpikeSupport.Fixture) throws {
        let key = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: fixture.window.windowNumber, context: nil,
            characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7
        ))
        fixture.textView.keyDown(with: key)
    }

    private func makeEditedFixture() throws -> EditorReplaceBatchSpikeSupport.Fixture {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: "one two")
        let view = fixture.textView
        view.setAccessibilityIdentifier(EditorAccessibility.textViewIdentifier)
        view.insertText("O", replacementRange: NSRange(location: 0, length: 1))
        XCTAssertEqual(fixture.model.source, "One two")
        XCTAssertTrue(view.undoManager?.canUndo == true)
        XCTAssertTrue(try previewTarget(in: fixture) === view)
        return fixture
    }

    private func previewTarget(in fixture: EditorReplaceBatchSpikeSupport.Fixture) throws -> NSResponder? {
        let installation = try XCTUnwrap(fixture.coordinator.currentDocumentBindingInstallation)
        return EditorSelectionProbe.previewUndoTarget(in: fixture.window, installations: [installation])
    }

    private func assertFreshHistory(in fixture: EditorReplaceBatchSpikeSupport.Fixture, restored: String) throws {
        let view = fixture.textView
        let history = try XCTUnwrap(view.undoManager)
        XCTAssertEqual(view.text, restored)
        XCTAssertEqual(fixture.model.source, restored)
        XCTAssertNil(try previewTarget(in: fixture))
        XCTAssertFalse(history.canUndo)
        XCTAssertFalse(history.canRedo)
        XCTAssertTrue(history.isUndoRegistrationEnabled)
        XCTAssertEqual(history.groupingLevel, 0)

        view.insertText("!", replacementRange: NSRange(location: restored.utf16.count, length: 0))
        XCTAssertEqual(fixture.model.source, restored + "!")
        let undo = Selector(("undo:"))
        let item = NSMenuItem(title: "Undo", action: undo, keyEquivalent: "z")
        let target = try XCTUnwrap(previewTarget(in: fixture))
        XCTAssertTrue(target.tryToPerform(undo, with: item))
        XCTAssertEqual(view.text, restored)
        XCTAssertEqual(fixture.model.source, restored)
        XCTAssertFalse(view.validateMenuItem(item), "A second Undo must not reach a pre-restore range")
        XCTAssertTrue(history.canRedo)
        history.redo()
        XCTAssertEqual(fixture.model.source, restored + "!")
    }
}
