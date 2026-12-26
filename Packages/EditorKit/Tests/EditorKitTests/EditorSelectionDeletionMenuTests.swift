import AppKit
@testable import EditorKit
import STTextView
import SwiftUI
import XCTest

@MainActor
final class EditorSelectionDeletionMenuTests: XCTestCase {
    private let source = "one two three four"
    private let one = NSRange(location: 0, length: 3)
    private let three = NSRange(location: 8, length: 5)
    private let caret = NSRange(location: 18, length: 0)

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testDirectInitializationValidatesBothAppKitEntryPoints() {
        let view = MarkdownSTTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        assertCommands(in: view, copy: false, edit: false)
        view.text = source
        view.selectRanges([one, caret])
        assertCommands(in: view, copy: true, edit: true)
        view.isEditable = false
        assertCommands(in: view, copy: true, edit: false)
        view.isSelectable = false
        XCTAssertEqual(view.allSelectedRanges, [one, caret])
        assertCommands(in: view, copy: false, edit: false)
        view.isEditable = true
        view.selectRanges([NSRange(location: 4, length: 0), caret])
        assertCommands(in: view, copy: false, edit: false)
    }

    func testOtherActionsKeepNativeValidationTitleAndState() throws {
        let fixture = try EditorSelectionDeletionTestSupport.makeFixture(source, selecting: [one, caret])
        let view = fixture.textView
        let menu = view as NSMenuItemValidation
        let interface = view as NSUserInterfaceValidations
        PrivateGeneralPasteboard.replacing { pasteboard in
            pasteboard.setString("plain", forType: .string)
            for name in ["selectAll:", "paste:", "undo:", "redo:", "toggleContinuousSpellChecking:"] {
                let action = NSSelectorFromString(name)
                let expected = NSMenuItem(title: "before", action: action, keyEquivalent: "")
                let enabled = (view as STTextView).validateMenuItem(expected)
                let validators: [(NSMenuItem) -> Bool] = [
                    menu.validateMenuItem,
                    { item in interface.validateUserInterfaceItem(item) },
                ]
                for validate in validators {
                    let item = NSMenuItem(title: "before", action: action, keyEquivalent: "")
                    XCTAssertEqual(validate(item), enabled, name)
                    XCTAssertEqual(item.title, expected.title, name)
                    XCTAssertEqual(item.state, expected.state, name)
                }
            }
        }
    }

    func testSingleSelectionDeleteIsBlockedWhenReadOnlyOrComposing() throws {
        let fixture = try EditorSelectionDeletionTestSupport.makeFixture(source, selecting: [one])
        let view = fixture.textView
        view.isEditable = false
        view.delete(nil)
        XCTAssertEqual(view.text, source)
        XCTAssertEqual(view.selectedRange(), one)
        view.isEditable = true
        view.setMarkedText("ㄊㄞ", selectedRange: NSRange(location: 0, length: 2), replacementRange: one)
        let marked = view.markedRange()
        view.textSelection = marked
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertEqual(view.allSelectedRanges, [marked])
        assertCommands(in: view, copy: true, edit: false)
        let composing = view.text
        view.delete(nil)
        XCTAssertEqual(view.text, composing)
        XCTAssertEqual(view.markedRange(), marked)
        XCTAssertEqual(fixture.model.publications, [])
    }

    func testCopyAndCutSkipEmptyCaretsOnThePasteboard() throws {
        for (ranges, expected) in [([one, caret], "one"), ([one, three, caret], "one\nthree")] {
            for cut in [false, true] {
                let fixture = try EditorSelectionDeletionTestSupport.makeFixture(source, selecting: ranges)
                PrivateGeneralPasteboard.replacing { pasteboard in
                    if cut {
                        fixture.textView.cut(nil)
                    } else {
                        fixture.textView.copy(nil)
                    }
                    XCTAssertEqual(pasteboard.string(forType: .string), expected)
                    XCTAssertNotNil(pasteboard.data(forType: .rtf))
                }
            }
        }
    }

    private func assertCommands(in view: MarkdownSTTextView, copy: Bool, edit: Bool) {
        let menu = view as NSMenuItemValidation
        let interface = view as NSUserInterfaceValidations
        for action in [#selector(NSText.cut(_:)), #selector(NSText.delete(_:)), #selector(NSText.copy(_:))] {
            let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
            let expected = action == #selector(NSText.copy(_:)) ? copy : edit
            XCTAssertEqual(menu.validateMenuItem(item), expected, NSStringFromSelector(action))
            XCTAssertEqual(interface.validateUserInterfaceItem(item), expected, NSStringFromSelector(action))
        }
    }

    func testVetoedStandaloneDeletionLeavesNoSelectionOnlyUndo() throws {
        let frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        let window = EditorFindControllerTestSupport.registerWindowForTeardown(
            NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        )
        let scrollView = MarkdownSTTextView.scrollableTextView(frame: frame)
        window.contentView = scrollView
        let view = try XCTUnwrap(scrollView.documentView as? MarkdownSTTextView)
        view.text = source
        let coordinator = MarkdownTextView(
            text: .constant(source), styledText: nil, selection: .constant(nil), showsLineNumbers: false
        ).makeCoordinator()
        view.textDelegate = coordinator
        view.selectRanges([one, three, caret])
        let manager = try XCTUnwrap(view.undoManager)
        manager.removeAllActions()
        let plugin = RejectDeletion()
        view.addPlugin(plugin)

        view.delete(nil)

        XCTAssertTrue(plugin.didReject)
        XCTAssertEqual(view.text, source)
        XCTAssertEqual(view.allSelectedRanges, [one, three, caret])
        XCTAssertFalse(manager.canUndo)
        XCTAssertFalse(coordinator.editingBehaviorGuard.isApplying)
        XCTAssertFalse(coordinator.isUserEditing)
    }
}

@MainActor
private final class RejectDeletion: STPlugin {
    var didReject = false

    func setUp(context: any Context) {
        context.events.shouldChangeText { [weak self] _, _ in
            self?.didReject = true
            return false
        }
    }
}
