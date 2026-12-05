import AppKit
@testable import PreviewKit
import WebKit
import XCTest

/// Undo asked for while the preview has the focus (`docs/preview-text-editing-design.md`
/// §2.8, gate PT5): the host view sends it to the stack source edits are steps of, and
/// keeps what WebKit registers out of every stack that is used.
@MainActor
final class PreviewTextEditUndoRoutingTests: XCTestCase {
    func testUndoAndRedoFromTheFocusedPreviewGoToTheEditorsStack() throws {
        let fixture = Fixture(testCase: self)
        fixture.controller.setTextEditingEnabled(true)
        var value = "edited"
        fixture.register { value = "original" } redo: { value = "edited" }

        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.controller.webView))
        let webKitManager = try XCTUnwrap(fixture.controller.webView.undoManager)
        XCTAssertFalse(webKitManager === fixture.editorUndo, "WebKit must not register in the editor's stack")
        XCTAssertFalse(webKitManager === fixture.window.undoManager)

        let undo = NSMenuItem(title: "Undo", action: #selector(PreviewWebHostView.undo(_:)), keyEquivalent: "z")
        XCTAssertTrue(fixture.host.validateUserInterfaceItem(undo))
        XCTAssertEqual(undo.title, fixture.editorUndo.undoMenuItemTitle)
        XCTAssertEqual(fixture.perform(#selector(PreviewWebHostView.undo(_:))), true)
        XCTAssertEqual(value, "original")

        let redo = NSMenuItem(title: "Redo", action: #selector(PreviewWebHostView.redo(_:)), keyEquivalent: "Z")
        XCTAssertFalse(fixture.host.validateUserInterfaceItem(undo), "Nothing is left to undo")
        XCTAssertTrue(fixture.host.validateUserInterfaceItem(redo))
        XCTAssertEqual(fixture.perform(#selector(PreviewWebHostView.redo(_:))), true)
        XCTAssertEqual(value, "edited")
    }

    func testTheHostViewTakesNoPartWhileTextEditingIsOff() {
        let fixture = Fixture(testCase: self)
        var undone = false
        fixture.register { undone = true } redo: {}

        XCTAssertTrue(fixture.window.makeFirstResponder(fixture.controller.webView))
        XCTAssertTrue(fixture.controller.webView.undoManager === fixture.window.undoManager)
        XCTAssertFalse(fixture.host.responds(to: #selector(PreviewWebHostView.undo(_:))))
        _ = fixture.perform(#selector(PreviewWebHostView.undo(_:)))
        XCTAssertFalse(undone, "The editor's stack is not reached from the preview")
    }

    @MainActor
    private final class Fixture {
        let controller: PreviewController
        let window: NSWindow
        let host: PreviewWebHostView
        /// Stands in for the editor's undo manager.
        let editorUndo = UndoManager()

        init(testCase: XCTestCase) {
            controller = PreviewController(previewIndexURL: nil)
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            host = PreviewWebHostView(webView: controller.webView)
            host.undoRouting = controller
            window.contentView = host
            editorUndo.groupsByEvent = false
            controller.textEditUndoManagerProvider = { [editorUndo] in editorUndo }
            testCase.addTeardownBlock { @MainActor [controller, window] in
                window.orderOut(nil)
                controller.invalidate()
            }
        }

        func register(undo: @escaping () -> Void, redo: @escaping () -> Void) {
            let action = UndoAction(undo: undo, redo: redo)
            action.register(in: editorUndo, undoing: true)
        }

        /// Sends the action from the first responder, as the Edit menu does.
        func perform(_ action: Selector) -> Bool? {
            window.firstResponder?.tryToPerform(action, with: nil)
        }
    }

    @MainActor
    private final class UndoAction {
        let undo: () -> Void
        let redo: () -> Void

        init(undo: @escaping () -> Void, redo: @escaping () -> Void) {
            self.undo = undo
            self.redo = redo
        }

        /// The undo manager does not retain its target, so the handler holds the action.
        func register(in manager: UndoManager, undoing: Bool) {
            manager.beginUndoGrouping()
            manager.registerUndo(withTarget: self) { [self] _ in
                MainActor.assumeIsolated {
                    (undoing ? self.undo : self.redo)()
                    self.register(in: manager, undoing: !undoing)
                }
            }
            manager.endUndoGrouping()
        }
    }
}
