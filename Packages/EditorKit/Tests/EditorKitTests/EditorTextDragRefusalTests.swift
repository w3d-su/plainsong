import AppKit
@testable import EditorKit
import STTextView
import SwiftUI
import XCTest

/// A drag remembers offsets when it starts and applies them at the drop. If the text is no
/// longer the one they were taken from, the drop must move nothing.
@MainActor
final class EditorTextDragRefusalTests: XCTestCase {
    private typealias Support = EditorTextDragTestSupport

    private let source = "one two three four"
    private let newer = "zero one two three four"
    private let three = NSRange(location: 8, length: 5)

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    /// App already holds a newer source that has not reached the editor.
    func testDropInAnEditorBehindAppInstallsTheNewerSourceAndMovesNothing() throws {
        for offset in [10, 18] {
            let fixture = try Support.makeFixture(source, selecting: three)
            fixture.model.source = newer
            fixture.model.revision = 5

            XCTAssertFalse(try Support.drag(in: fixture.textView, to: offset))

            XCTAssertEqual(fixture.model.source, newer)
            XCTAssertEqual(fixture.model.revision, 5)
            XCTAssertEqual(fixture.model.publications, [])
            XCTAssertFalse(fixture.textView.undoManager?.canUndo == true)
            if offset == 18 {
                XCTAssertEqual(Support.text(in: fixture), newer)
                XCTAssertEqual(Support.selections(in: fixture), [NSRange(location: offset, length: 0)])
            } else {
                // A drop on the original text does not even request writer activation.
                XCTAssertEqual(Support.text(in: fixture), source)
                XCTAssertEqual(Support.selections(in: fixture), [three])
            }
        }
    }

    /// The newer source, such as a reload from disk, arrives between the start and the drop.
    func testDropAfterTheTextChangedDuringTheDragMovesNothing() throws {
        for offset in [0, 10, 23] {
            let fixture = try Support.makeFixture(source, selecting: three)

            let performed = try Support.drag(in: fixture.textView, to: offset) {
                fixture.model.source = newer
                fixture.model.revision = 5
                XCTAssertTrue(try XCTUnwrap(fixture.model.sourceSynchronizer)(fixture.model.snapshot))
            }

            XCTAssertFalse(performed)
            XCTAssertEqual(Support.text(in: fixture), newer)
            XCTAssertEqual(fixture.model.source, newer)
            XCTAssertEqual(fixture.model.publications, [])
            XCTAssertEqual(Support.selections(in: fixture), [NSRange(location: offset, length: 0)])
        }
    }

    /// Rename and Move advance App's revision and keep the text, so the offsets still hold.
    func testNewerRevisionOfTheSameSourceStillMovesTheText() throws {
        let fixture = try Support.makeFixture(source, selecting: three)

        XCTAssertTrue(try Support.drag(in: fixture.textView, to: 18) { fixture.model.revision = 5 })

        XCTAssertEqual(Support.text(in: fixture), "one two  fourthree")
        XCTAssertEqual(fixture.model.source, "one two  fourthree")
    }

    func testRejectedWriterActivationMovesNothingAndLeavesNoUndoStep() throws {
        let fixture = try Support.makeFixture(source, selecting: three)
        fixture.model.rejectsWriterActivations = true
        let font = NSFont.boldSystemFont(ofSize: 31)
        fixture.textView.setWYSIWYGSelection(anchor: NSMaxRange(three), activeEnd: three.location)
        fixture.textView.typingAttributes[.font] = font

        XCTAssertFalse(try Support.drag(in: fixture.textView, to: 18))

        XCTAssertEqual(Support.text(in: fixture), source)
        XCTAssertEqual(Support.selections(in: fixture), [three])
        XCTAssertEqual(fixture.textView.currentWYSIWYGSelectionExtension()?.anchor, NSMaxRange(three))
        XCTAssertEqual(fixture.textView.typingAttributes[.font] as? NSFont, font)
        XCTAssertEqual(fixture.model.publications, [])
        XCTAssertFalse(fixture.textView.undoManager?.canUndo == true)
    }

    func testRejectedActivationInstallingShorterSourceKeepsClampedCaret() throws {
        let fixture = try Support.makeFixture(source, selecting: three)
        fixture.model.rejectsWriterActivations = true
        fixture.model.source = "new"
        fixture.model.revision = 5

        XCTAssertFalse(try Support.drag(in: fixture.textView, to: 18))

        XCTAssertEqual(Support.text(in: fixture), "new")
        XCTAssertEqual(Support.selections(in: fixture), [NSRange(location: 3, length: 0)])
        XCTAssertEqual(fixture.model.publications, [])
        XCTAssertFalse(fixture.textView.undoManager?.canUndo == true)
    }

    func testInvalidDropLocationsAreRefusedBeforeMovingText() throws {
        let fixture = try Support.makeFixture(source, selecting: three)
        let session = try Support.beginDrag(in: fixture.textView)
        defer { fixture.textView.draggingSession(session, endedAt: .zero, operation: []) }
        let origin = try XCTUnwrap(fixture.textView.textDragOrigin)
        for offset in [-1, NSNotFound, 19] {
            XCTAssertFalse(origin.allowsInsertion(at: offset))
        }
        XCTAssertTrue(origin.allowsInsertion(at: 18))
    }

    func testReadOnlyEditorRefusesInternalMove() throws {
        for readOnlyAtStart in [false, true] {
            let fixture = try Support.makeFixture(source, selecting: three)
            let view = fixture.textView
            view.isEditable = !readOnlyAtStart
            let session = try Support.beginDrag(in: view)
            let info = EditorDraggingInfo(string: "three", source: view, window: fixture.window)
            _ = view.draggingEntered(info)
            view.textSelection = NSRange(location: 18, length: 0)
            XCTAssertEqual(view.selectedRange(), NSRange(location: 18, length: 0))
            view.isEditable = false
            let activations = fixture.model.writerActivations

            XCTAssertFalse(Support.finish(session, info: info, in: view))
            XCTAssertEqual(Support.selections(in: fixture), [three])
            XCTAssertEqual(Support.text(in: fixture), source)
            XCTAssertEqual(fixture.model.writerActivations, activations)
            XCTAssertEqual(fixture.model.publications, [])
            XCTAssertFalse(view.undoManager?.canUndo == true)
        }
    }

    func testWYSIWYGRejectionPublishesRestoredSelectionAfterHover() throws {
        var observed: [NSRange?] = []
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(
            source: source, enableWYSIWYG: true,
            selectionBinding: Binding(get: { observed.last ?? nil }, set: { observed.append($0) })
        )
        let view = fixture.textView
        view.setWYSIWYGSelection(anchor: NSMaxRange(three), activeEnd: three.location)
        fixture.model.rejectsWriterActivations = true
        let point = try Support.point(at: 4, in: view)
        observed.removeAll()

        XCTAssertFalse(try Support.drag(in: view, throughWindowPoints: [point]))

        XCTAssertTrue(observed.contains(NSRange(location: 4, length: 0)))
        XCTAssertEqual(observed.last ?? nil, three)
        XCTAssertEqual(view.currentWYSIWYGSelectionExtension()?.anchor, NSMaxRange(three))
        XCTAssertEqual(view.currentWYSIWYGSelectionExtension()?.activeEnd, three.location)
        XCTAssertEqual(fixture.model.publications, [])
    }

    func testMissingDropPointRestoresSelectionWithoutActivatingWriter() throws {
        let fixture = try Support.makeFixture(source, selecting: three)
        let view = fixture.textView
        let session = try Support.beginDrag(in: view)
        let info = EditorDraggingInfo(string: "three", source: view, window: fixture.window)
        _ = view.draggingEntered(info)
        view.textLayoutManager.textSelections = []
        let activations = fixture.model.writerActivations

        XCTAssertFalse(Support.finish(session, info: info, in: view))
        XCTAssertEqual(Support.selections(in: fixture), [three])
        XCTAssertEqual(fixture.model.writerActivations, activations)
        XCTAssertEqual(Support.text(in: fixture), source)
        XCTAssertFalse(view.undoManager?.canUndo == true)
    }

    /// Zhuyin, with part of the composition selected. The insertion ended the composition after
    /// the deletion, so `ㄞㄨ` dropped at the start also removed the text next to it.
    func testDropDuringACompositionMovesNothing() throws {
        for offset in [0, 4, 6, 10] {
            let fixture = try Support.makeFixture("one two", selecting: NSRange(location: 3, length: 0))
            let textView = fixture.textView
            textView.setMarkedText(
                "ㄊㄞㄨ",
                selectedRange: NSRange(location: 1, length: 2),
                replacementRange: .notFound
            )
            let selected = NSRange(location: 4, length: 2)
            textView.textSelection = selected

            XCTAssertFalse(try Support.drag(in: textView, to: offset))

            XCTAssertEqual(Support.text(in: fixture), "oneㄊㄞㄨ two")
            XCTAssertEqual(textView.markedRange(), NSRange(location: 3, length: 3))
            XCTAssertEqual(Support.selections(in: fixture), [selected])
            XCTAssertEqual(fixture.model.publications, [])
            textView.insertText("台", replacementRange: .notFound)
            XCTAssertEqual(fixture.model.source, "one台 two")
        }
    }
}
