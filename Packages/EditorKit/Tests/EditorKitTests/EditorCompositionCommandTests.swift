import AppKit
@testable import EditorKit
import XCTest

/// Commands and cancellation while an input method composes text.
@MainActor
final class EditorCompositionCommandTests: XCTestCase {
    private typealias Support = EditorReplaceBatchSpikeSupport

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testUndoAndRedoAreRefusedOnlyWhileComposing() throws {
        let view = try makeTypedFixture().textView
        for action in ["undo:", "redo:"] {
            XCTAssertEqual(validates(action, in: view), [action == "undo:", action == "undo:"], action)
        }
        compose("ㄋ", in: view)
        for action in ["undo:", "redo:"] {
            XCTAssertEqual(validates(action, in: view), [false, false], action)
        }
        view.insertText("你", replacementRange: .notFound)
        XCTAssertEqual(Support.viewText(in: view), "abc你")
        XCTAssertEqual(validates("undo:", in: view), [true, true])
    }

    /// Escape calls `unmarkText`, and an input method can also mark an empty string. The source
    /// used to stay pending after both, and App refuses to save a pending source.
    func testACancelledCompositionSettlesWithoutAnotherKey() async throws {
        for marksEmptyString in [false, true] {
            let fixture = try makeTypedFixture()
            compose("ㄋ", in: fixture.textView)
            await settle()
            XCTAssertTrue(fixture.textView.hasMarkedText())
            XCTAssertTrue(fixture.coordinator.isSourceSynchronizationPending)

            if marksEmptyString { compose("", in: fixture.textView) } else { fixture.textView.unmarkText() }
            await settle()

            XCTAssertFalse(fixture.textView.hasMarkedText())
            XCTAssertFalse(fixture.coordinator.isSourceSynchronizationPending)
            XCTAssertEqual(fixture.model.source, "abc")
            XCTAssertEqual(Support.viewText(in: fixture.textView), "abc")
            compose("ㄋ", in: fixture.textView)
            fixture.textView.insertText("你", replacementRange: .notFound)
            XCTAssertEqual(fixture.model.source, "abc你")
        }
    }

    func testAccessibilityValueIsOneUndoStep() throws {
        for replacement in ["hi", "a completely different text", ""] {
            let fixture = try makeTypedFixture()
            let history = try XCTUnwrap(fixture.textView.undoManager)
            fixture.textView.setAccessibilityValue(replacement)
            XCTAssertEqual(fixture.model.source, replacement)

            history.undo()
            XCTAssertEqual(fixture.model.source, "abc")
            history.undo()
            XCTAssertEqual(fixture.model.source, "")
            history.redo()
            history.redo()
            XCTAssertEqual(fixture.model.source, replacement)
        }
    }

    func testAccessibilityValueIsIgnoredWhileComposingOrReadOnly() throws {
        let view = try makeTypedFixture().textView
        compose("ㄋ", in: view)
        view.setAccessibilityValue("replaced")
        XCTAssertEqual(Support.viewText(in: view), "abcㄋ")
        view.unmarkText()
        view.isEditable = false
        view.setAccessibilityValue("replaced")
        XCTAssertEqual(Support.viewText(in: view), "abc")
    }

    private func makeTypedFixture() throws -> Support.Fixture {
        let fixture = try Support.makeFixture(source: "")
        fixture.textView.insertText("abc", replacementRange: .notFound)
        XCTAssertEqual(fixture.model.source, "abc")
        return fixture
    }

    private func compose(_ marked: String, in view: MarkdownSTTextView) {
        view.setMarkedText(
            marked, selectedRange: NSRange(location: marked.utf16.count, length: 0), replacementRange: .notFound
        )
    }

    private func settle() async {
        for _ in 0 ..< 16 {
            await Task.yield()
        }
    }

    private func validates(_ action: String, in view: MarkdownSTTextView) -> [Bool] {
        let item = NSMenuItem(title: "", action: NSSelectorFromString(action), keyEquivalent: "")
        return [
            (view as NSMenuItemValidation).validateMenuItem(item),
            (view as NSUserInterfaceValidations).validateUserInterfaceItem(item),
        ]
    }
}
