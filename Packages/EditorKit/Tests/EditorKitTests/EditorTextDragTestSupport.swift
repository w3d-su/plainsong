import AppKit
@testable import EditorKit
import ObjectiveC
import STTextView
import XCTest

/// Text drags without the mouse: AppKit's callbacks in the order it sends them, with a
/// stand-in dragging session, so a test run never puts a real drag under the pointer.
@MainActor
enum EditorTextDragTestSupport {
    typealias Fixture = EditorReplaceBatchSpikeSupport.Fixture

    static func makeFixture(
        _ source: String,
        selecting range: NSRange,
        enableWYSIWYG: Bool = false
    ) throws -> Fixture {
        let fixture = try EditorReplaceBatchSpikeSupport.makeFixture(source: source, enableWYSIWYG: enableWYSIWYG)
        fixture.textView.textSelection = range
        return fixture
    }

    /// Drags the current selection and drops it at `offset`. `whileDragging` runs between the
    /// two. Returns what AppKit is told: false makes the dragged text slide back.
    @discardableResult
    static func drag(
        in textView: MarkdownSTTextView,
        to offset: Int,
        whileDragging: () throws -> Void = {}
    ) throws -> Bool {
        let session = try beginDrag(in: textView)
        let info = EditorDraggingInfo(string: "dragged text", source: textView, window: textView.window)
        _ = textView.draggingEntered(info)
        try whileDragging()
        // `draggingUpdated` moves the caret to the drop point.
        textView.textSelection = NSRange(location: offset, length: 0)
        return finish(session, info: info, in: textView)
    }

    /// The same drag with real drop points, so STTextView's hit test picks the offset.
    @discardableResult
    static func drag(in textView: MarkdownSTTextView, throughWindowPoints points: [NSPoint]) throws -> Bool {
        let session = try beginDrag(in: textView)
        let info = EditorDraggingInfo(string: "dragged text", source: textView, window: textView.window)
        _ = textView.draggingEntered(info)
        for point in points {
            info.draggingLocation = point
            XCTAssertEqual(textView.draggingUpdated(info), .move)
        }
        return finish(session, info: info, in: textView)
    }

    /// A drop that no drag in this editor started, such as text from another app.
    static func dropFromOutside(
        _ info: EditorDraggingInfo,
        in textView: MarkdownSTTextView,
        at point: NSPoint? = nil
    ) -> Bool {
        _ = textView.draggingEntered(info)
        if let point {
            info.draggingLocation = point
            XCTAssertFalse(textView.draggingUpdated(info).isEmpty)
        }
        return drop(info, in: textView)
    }

    static func point(at offset: Int, in textView: MarkdownSTTextView) throws -> NSPoint {
        let window = try XCTUnwrap(textView.window)
        let rect = textView.firstRect(forCharacterRange: NSRange(location: offset, length: 1), actualRange: nil)
        return window.convertPoint(fromScreen: NSPoint(x: rect.minX + 1, y: rect.midY))
    }

    static func beginDrag(in textView: MarkdownSTTextView) throws -> NSDraggingSession {
        let event = try dragEvent(in: textView)
        return try StandInDraggingSession.replacingAppKit {
            _ = textView.beginDraggingSession(with: [], event: event, source: textView)
        }.session
    }

    /// Fires STTextView's own press-and-drag action, which draws and places the dragged text,
    /// and returns the item AppKit would show under the pointer.
    static func itemOfPressDrag(in textView: MarkdownSTTextView) throws -> NSDraggingItem {
        let press = try XCTUnwrap(textView.gestureRecognizers.first { $0 is NSPressGestureRecognizer })
        let target = try XCTUnwrap(press.target)
        let action = try XCTUnwrap(press.action)
        // STTextView hands AppKit the application's current event.
        let application = NSApplication.shared
        try application.postEvent(dragEvent(in: textView), atStart: true)
        XCTAssertNotNil(application.nextEvent(
            matching: .leftMouseDragged, until: .distantPast, inMode: .default, dequeue: true
        ))
        let drag = try StandInDraggingSession.replacingAppKit { _ = target.perform(action, with: press) }
        textView.draggingSession(drag.session, endedAt: .zero, operation: [])
        XCTAssertEqual(drag.items.count, 1)
        return try XCTUnwrap(drag.items.first)
    }

    private static func dragEvent(in textView: MarkdownSTTextView) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: textView.window?.windowNumber ?? 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
    }

    static func finish(
        _ session: NSDraggingSession,
        info: EditorDraggingInfo,
        in textView: MarkdownSTTextView
    ) -> Bool {
        let performed = drop(info, in: textView)
        textView.draggingSession(session, endedAt: .zero, operation: performed ? .move : [])
        return performed
    }

    /// AppKit asks first, and a refusal skips the rest.
    private static func drop(_ info: EditorDraggingInfo, in textView: MarkdownSTTextView) -> Bool {
        defer { info.draggingPasteboard.releaseGlobally() }
        guard textView.prepareForDragOperation(info), textView.performDragOperation(info) else { return false }
        textView.concludeDragOperation(info)
        return true
    }

    static func selections(in fixture: Fixture) -> [NSRange] {
        fixture.textView.textLayoutManager.textSelections.flatMap(\.textRanges).map {
            NSRange($0, in: fixture.textView.textContentManager)
        }
    }

    static func text(in fixture: Fixture) -> String {
        EditorReplaceBatchSpikeSupport.viewText(in: fixture.textView)
    }
}

/// Replaces `NSView`'s drag start while a test begins one. Like AppKit, it tells the source
/// that the session begins. It keeps the items AppKit would have shown.
@MainActor
private enum StandInDraggingSession {
    struct Drag {
        let session: NSDraggingSession
        let items: [NSDraggingItem]
    }

    static func replacingAppKit(_ body: () -> Void) throws -> Drag {
        let method = try XCTUnwrap(class_getInstanceMethod(
            NSView.self, #selector(NSView.beginDraggingSession(with:event:source:))
        ))
        var drag: Drag?
        let replacement: @convention(block) (NSView, NSArray, NSEvent, any NSDraggingSource)
            -> NSDraggingSession = { _, items, _, source in
                let session = NSDraggingSession()
                drag = Drag(session: session, items: items.compactMap { $0 as? NSDraggingItem })
                source.draggingSession?(session, willBeginAt: .zero)
                return session
            }
        let original = method_setImplementation(method, imp_implementationWithBlock(replacement))
        defer { imp_removeBlock(method_setImplementation(method, original)) }
        body()
        return try XCTUnwrap(drag, "no drag began")
    }
}

/// The drop AppKit describes to a view. Its pasteboard is private and released after the drop.
@MainActor
final class EditorDraggingInfo: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingSource: Any?
    let draggingDestinationWindow: NSWindow?
    var draggingLocation = NSPoint.zero
    let draggingSourceOperationMask: NSDragOperation = [.copy, .move]
    let draggedImageLocation = NSPoint.zero
    let draggingSequenceNumber = 1
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    let springLoadingHighlight = NSSpringLoadingHighlight.none

    /// The macOS 15 SDK declares this one requirement outside the main actor.
    nonisolated var draggedImage: NSImage? {
        nil
    }

    init(string: String, source: Any? = nil, window: NSWindow?) {
        draggingSource = source
        draggingDestinationWindow = window
        super.init()
        draggingPasteboard.clearContents()
        draggingPasteboard.setString(string, forType: .string)
    }

    init(fileURL: URL, window: NSWindow?) {
        draggingSource = nil
        draggingDestinationWindow = window
        super.init()
        draggingPasteboard.clearContents()
        draggingPasteboard.writeObjects([fileURL as NSURL])
    }

    func slideDraggedImage(to _: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options _: NSDraggingItemEnumerationOptions,
        for _: NSView?,
        classes _: [AnyClass],
        searchOptions _: [NSPasteboard.ReadingOptionKey: Any],
        using _: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}
