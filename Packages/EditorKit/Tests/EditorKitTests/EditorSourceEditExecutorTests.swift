import AppKit
@testable import EditorKit
import MarkdownCore
import SwiftUI
import XCTest

/// Source edits planned outside the editor (`docs/preview-text-editing-design.md` §2.7,
/// gate PT3): the writer-authorized range write an edit made in the preview takes, its
/// refusals, and the undo step of a typed run.
@MainActor
final class EditorSourceEditExecutorTests: XCTestCase {
    private typealias Fixture = EditorReplaceBatchSpikeSupport.Fixture

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testAReplacementIsAppliedPublishedAndOneUndoStep() throws {
        let fixture = try makeFixture("# 嗨🎉 world\n")
        let world = ("# 嗨🎉 world\n" as NSString).range(of: "world")
        XCTAssertEqual(perform(fixture, world, expected: "world", replacement: "世界"), .applied(revision: 1))
        XCTAssertEqual(fixture.model.source, "# 嗨🎉 世界\n")
        XCTAssertEqual(fixture.textView.selectedRange(), NSRange(location: 0, length: 0), "The editor's caret stays")

        XCTAssertEqual(undoAll(fixture), 1)
        XCTAssertEqual(fixture.model.source, "# 嗨🎉 world\n")
        fixture.textView.undoManager?.redo()
        XCTAssertEqual(fixture.model.source, "# 嗨🎉 世界\n")
    }

    func testConsecutiveInsertionsAreOneUndoStep() throws {
        let fixture = try makeFixture("Hello\n")
        for (index, character) in ["臺", "北", "!"].enumerated() {
            let outcome = perform(
                fixture,
                NSRange(location: 5 + index, length: 0),
                expected: "",
                replacement: character
            )
            XCTAssertEqual(outcome, .applied(revision: index + 1))
        }
        XCTAssertEqual(fixture.model.source, "Hello臺北!\n")

        XCTAssertEqual(undoAll(fixture), 1, "A typed run is one step, as typing in the editor is")
        XCTAssertEqual(fixture.model.source, "Hello\n")
        XCTAssertFalse(fixture.model.isDirty)
        fixture.textView.undoManager?.redo()
        XCTAssertEqual(fixture.model.source, "Hello臺北!\n")
        XCTAssertEqual(undoAll(fixture), 1)
        XCTAssertEqual(fixture.model.source, "Hello\n")
    }

    func testDeletingBackIntoARunAndEscapingItsLastCharacterStayInTheRun() throws {
        let fixture = try makeFixture("Hello\n")
        _ = perform(fixture, NSRange(location: 5, length: 0), expected: "", replacement: " 1")
        _ = perform(fixture, NSRange(location: 7, length: 0), expected: "", replacement: ".")
        // The planner escapes the period when the next character would make a list of it.
        _ = perform(fixture, NSRange(location: 7, length: 1), expected: ".", replacement: "\\. x")
        _ = perform(fixture, NSRange(location: 10, length: 1), expected: "x", replacement: "")
        XCTAssertEqual(fixture.model.source, "Hello 1\\. \n")

        XCTAssertEqual(undoAll(fixture), 1)
        XCTAssertEqual(fixture.model.source, "Hello\n")
    }

    func testARunEndsWhereTheNextWriteIsNotAtItsEnd() throws {
        let fixture = try makeFixture("Hello\n")
        _ = perform(fixture, NSRange(location: 5, length: 0), expected: "", replacement: "a")
        _ = perform(fixture, NSRange(location: 0, length: 0), expected: "", replacement: "X")
        _ = perform(fixture, NSRange(location: 1, length: 0), expected: "", replacement: "Y")
        // Deleting text the run did not type is a step of its own, and ends the run.
        _ = perform(fixture, NSRange(location: 2, length: 1), expected: "H", replacement: "")
        _ = perform(fixture, NSRange(location: 2, length: 0), expected: "", replacement: "h")
        XCTAssertEqual(fixture.model.source, "XYhelloa\n")

        let undoManager = try XCTUnwrap(fixture.textView.undoManager)
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "XYelloa\n")
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "XYHelloa\n")
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "Helloa\n")
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "Hello\n")
        XCTAssertFalse(undoManager.canUndo)
    }

    func testTypingInTheEditorEndsTheRun() throws {
        let fixture = try makeFixture("Hello\n")
        _ = perform(fixture, NSRange(location: 5, length: 0), expected: "", replacement: "a")
        fixture.textView.insertText("!", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(fixture.model.source, "!Helloa\n")
        // At the run's end as the run knew it, but after a change the run did not make.
        _ = perform(fixture, NSRange(location: 7, length: 0), expected: "", replacement: "b")
        XCTAssertEqual(fixture.model.source, "!Helloab\n")

        let undoManager = try XCTUnwrap(fixture.textView.undoManager)
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "!Helloa\n")
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "Helloa\n")
        undoManager.undo()
        XCTAssertEqual(fixture.model.source, "Hello\n")
    }

    func testStaleOrMismatchedRequestsChangeNothing() throws {
        let fixture = try makeFixture("café\n")
        let end = NSRange(location: 4, length: 0)
        XCTAssertEqual(perform(fixture, end, expected: "", replacement: "!", revision: 3), .refused(.staleRevision))
        XCTAssertEqual(
            perform(fixture, end, expected: "", replacement: "!", identity: EditorDocumentIdentity(rawValue: "other")),
            .refused(.staleIdentity)
        )
        XCTAssertEqual(
            perform(fixture, NSRange(location: 9, length: 0), expected: "", replacement: "!"),
            .refused(.rangeMismatch)
        )
        // Canonically equal is not equal: the range must hold exactly these UTF-16 units.
        XCTAssertEqual(
            perform(fixture, NSRange(location: 3, length: 1), expected: "e\u{301}", replacement: "e"),
            .refused(.rangeMismatch)
        )
        XCTAssertEqual(
            perform(fixture, end, expected: "", replacement: "!", authorization: .refused()),
            .refused(.unauthorized)
        )

        XCTAssertEqual(fixture.model.source, "café\n")
        XCTAssertEqual(fixture.model.revision, 0)
        XCTAssertEqual(fixture.model.writerActivations, 0, "A refused request never asks for the writer")
        XCTAssertFalse(fixture.textView.undoManager?.canUndo == true)
    }

    func testMarkedTextInTheEditorRefuses() throws {
        let fixture = try makeFixture("Hello\n")
        fixture.textView.setMarkedText(
            "ㄊ",
            selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: 5, length: 0)
        )
        XCTAssertTrue(fixture.textView.hasMarkedText())
        XCTAssertEqual(
            perform(fixture, NSRange(location: 0, length: 0), expected: "", replacement: "!"),
            .refused(.markedText)
        )
    }

    func testARejectedPublicationLeavesNoUndoStepAndNoRun() throws {
        let fixture = try makeFixture("Hello\n")
        _ = perform(fixture, NSRange(location: 5, length: 0), expected: "", replacement: "a")
        fixture.model.rejectsPublications = true
        XCTAssertEqual(
            perform(fixture, NSRange(location: 6, length: 0), expected: "", replacement: "b"),
            .refused(.writeNotApplied)
        )
        XCTAssertEqual(
            perform(fixture, NSRange(location: 0, length: 1), expected: "H", replacement: "J"),
            .refused(.writeNotApplied)
        )
        XCTAssertEqual(fixture.model.source, "Helloa\n")
        XCTAssertEqual(EditorReplaceBatchSpikeSupport.viewText(in: fixture.textView), "Helloa\n")

        fixture.model.rejectsPublications = false
        XCTAssertEqual(undoAll(fixture), 1, "Only the applied insertion is undone")
        XCTAssertEqual(fixture.model.source, "Hello\n")
    }

    func testARejectedWriterActivationRefuses() throws {
        let fixture = try makeFixture("Hello\n")
        fixture.model.rejectsWriterActivations = true
        XCTAssertEqual(
            perform(fixture, NSRange(location: 5, length: 0), expected: "", replacement: "a"),
            .refused(.writerPreflightFailed)
        )
        XCTAssertEqual(fixture.model.source, "Hello\n")
        XCTAssertFalse(fixture.textView.undoManager?.canUndo == true)
    }

    func testTheDispatcherReachesTheWindowsInstalledEditorWithoutFocus() throws {
        let fixture = try makeFixture("Hello\n")
        // The App's editor carries this identifier; the test fixture's does not.
        fixture.textView.setAccessibilityIdentifier(EditorAccessibility.textViewIdentifier)
        let installation = try XCTUnwrap(fixture.coordinator.currentDocumentBindingInstallation)
        let request = EditorSourceEditRequest(
            documentIdentity: fixture.coordinator.currentDocumentIdentity,
            sourceRevision: 0,
            range: NSRange(location: 5, length: 0),
            expected: "",
            replacement: "!"
        )
        let unknown = EditorSourceEditCommand(request: request, authorization: .allowed(), installations: [])
        XCTAssertEqual(EditorSourceEditDispatcher.send(unknown, toEditorIn: fixture.window), .editorNotInstalled)
        let empty = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        empty.isReleasedWhenClosed = false
        let command = EditorSourceEditCommand(
            request: request,
            authorization: .allowed(),
            installations: [installation]
        )
        XCTAssertEqual(EditorSourceEditDispatcher.send(command, toEditorIn: empty), .noEditorInWindow)

        XCTAssertEqual(
            EditorSourceEditDispatcher.send(command, toEditorIn: fixture.window),
            .delivered(.applied(revision: 1))
        )
        XCTAssertEqual(fixture.model.source, "Hello!\n")
        XCTAssertFalse(fixture.window.firstResponder === fixture.textView)
    }

    /// Undo asked for in the preview reaches the editor's stack only where an edit would be
    /// delivered (gate PT5): not for another document, and not while the editor composes.
    func testTheEditorsUndoManagerIsReachedOnlyWhereAnEditWouldBeDelivered() throws {
        let fixture = try makeFixture("Hello\n")
        fixture.textView.setAccessibilityIdentifier(EditorAccessibility.textViewIdentifier)
        let installation = try XCTUnwrap(fixture.coordinator.currentDocumentBindingInstallation)
        let editorUndo = try XCTUnwrap(fixture.textView.undoManager)
        func undoManager(in window: NSWindow, _ installations: Set<EditorDocumentBindingInstallation>) -> UndoManager? {
            EditorSourceEditDispatcher.undoManager(ofEditorIn: window, installations: installations)
        }

        XCTAssertTrue(undoManager(in: fixture.window, [installation]) === editorUndo)
        XCTAssertNil(undoManager(in: fixture.window, []), "The editor shows another document")
        let empty = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        empty.isReleasedWhenClosed = false
        XCTAssertNil(undoManager(in: empty, [installation]))

        fixture.textView.setMarkedText(
            "ㄊ",
            selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: 5, length: 0)
        )
        XCTAssertNil(undoManager(in: fixture.window, [installation]), "Not while the editor composes")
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
        replacement: String,
        revision: Int? = nil,
        identity: EditorDocumentIdentity? = nil,
        authorization: EditorReplaceAuthorization = .allowed()
    ) -> EditorSourceEditOutcome {
        fixture.coordinator.performSourceEdit(
            EditorSourceEditRequest(
                documentIdentity: identity ?? fixture.coordinator.currentDocumentIdentity,
                sourceRevision: revision ?? fixture.model.revision,
                range: range,
                expected: expected,
                replacement: replacement
            ),
            authorization: authorization,
            in: fixture.textView
        )
    }

    private func undoAll(_ fixture: Fixture) -> Int {
        var steps = 0
        while fixture.textView.undoManager?.canUndo == true, steps < 10 {
            fixture.textView.undoManager?.undo()
            steps += 1
        }
        return steps
    }
}

extension EditorSourceEditExecutorTests {
    func testReadOnlyEditorRefusesWritesAndPreviewUndo() throws {
        let fixture = try makeFixture("Hello")
        let view = fixture.textView
        view.setAccessibilityIdentifier(EditorAccessibility.textViewIdentifier)
        let installation = try XCTUnwrap(fixture.coordinator.currentDocumentBindingInstallation)
        let manager = try XCTUnwrap(view.undoManager)
        let end = NSRange(location: 5, length: 0)
        XCTAssertEqual(perform(fixture, end, expected: "", replacement: "!"), .applied(revision: 1))
        XCTAssertTrue(manager.canUndo)
        let activations = fixture.model.writerActivations
        view.isEditable = false
        XCTAssertEqual(perform(fixture, end, expected: "", replacement: "?"), .refused(.unauthorized))
        XCTAssertEqual(fixture.model.writerActivations, activations)
        XCTAssertNil(EditorSourceEditDispatcher.undoManager(ofEditorIn: fixture.window, installations: [installation]))
        manager.undo()
        XCTAssertEqual(EditorReplaceBatchSpikeSupport.viewText(in: view), "Hello!")
        XCTAssertEqual(fixture.model.source, "Hello!")
    }

    func testWriterActivationCanMakeTheEditorReadOnlyOrPrepareAnotherDocument() throws {
        for prepare in [false, true] {
            let fixture = try makeFixture("Hello")
            let view = fixture.textView
            let coordinator = fixture.coordinator
            fixture.model.onWriterActivation = {
                if prepare {
                    _ = coordinator.prepareDocumentTransition(
                        text: .constant("Other"), selection: .constant(nil),
                        documentIdentity: EditorDocumentIdentity(rawValue: "other"),
                        navigationCommand: nil, in: view
                    )
                } else {
                    view.isEditable = false
                }
            }
            defer { fixture.model.onWriterActivation = nil }
            XCTAssertEqual(
                perform(fixture, NSRange(location: 0, length: 1), expected: "H", replacement: "J"),
                .refused(.writerPreflightFailed)
            )
            XCTAssertEqual(EditorReplaceBatchSpikeSupport.viewText(in: view), "Hello")
            XCTAssertTrue(fixture.model.publications.isEmpty)
            XCTAssertFalse(view.undoManager?.canUndo == true)
        }
    }

    func testWriterActivationCannotInstallItsSnapshotOverAnotherBinding() throws {
        let fixture = try makeFixture("Hello")
        let other = EditorReplaceBatchSpikeSupport.Model(source: "Other")
        other.revision = 9
        fixture.model.onWriterActivation = {
            MarkdownTextView(
                text: Binding(get: { other.source }, set: { other.source = $0 }),
                styledText: nil, selection: .constant(nil), showsLineNumbers: false,
                documentIdentity: EditorDocumentIdentity(rawValue: "other"),
                documentBindingID: other.bindingID, documentSourceContract: other.makeContract()
            ).updateRepresentedTextView(fixture.scrollView, coordinator: fixture.coordinator)
        }
        defer { fixture.model.onWriterActivation = nil }
        XCTAssertEqual(
            perform(fixture, NSRange(location: 5, length: 0), expected: "", replacement: "!"),
            .refused(.writerPreflightFailed)
        )
        XCTAssertEqual(fixture.coordinator.currentInstalledSourceSnapshot, other.snapshot)
        XCTAssertEqual(EditorReplaceBatchSpikeSupport.viewText(in: fixture.textView), "Other")
        XCTAssertTrue(other.publications.isEmpty)
        XCTAssertTrue(fixture.model.publications.isEmpty)
    }

    func testWriterActivationRechecksLiveSourceEvenOutsideTheInsertionRange() throws {
        let source = String(repeating: "a", count: 5000)
        let fixture = try makeFixture(source)
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: fixture.textView))
        fixture.model.onWriterActivation = {
            fixture.coordinator.isUpdating = true
            defer { fixture.coordinator.isUpdating = false }
            storage.replaceCharacters(in: NSRange(location: 0, length: 1), with: "b")
        }
        defer { fixture.model.onWriterActivation = nil }
        XCTAssertEqual(
            perform(fixture, NSRange(location: 5000, length: 0), expected: "", replacement: "!"),
            .refused(.writerPreflightFailed)
        )
        XCTAssertEqual(storage.string, "b" + String(source.dropFirst()))
        XCTAssertTrue(fixture.model.publications.isEmpty)
    }

    func testWriterActivationCanAdvanceOnlyTheRevision() throws {
        let fixture = try makeFixture("Hello")
        fixture.model.revision = 1
        XCTAssertEqual(
            perform(fixture, NSRange(location: 5, length: 0), expected: "", replacement: "!", revision: 0),
            .applied(revision: 2)
        )
        XCTAssertEqual(fixture.model.source, "Hello!")
        XCTAssertEqual(undoAll(fixture), 1)
        XCTAssertEqual(fixture.model.source, "Hello")
    }
}
