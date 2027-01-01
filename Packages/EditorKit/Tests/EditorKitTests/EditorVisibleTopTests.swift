@testable import EditorKit
import STTextView
import SwiftUI
import XCTest

@MainActor
final class EditorVisibleTopTests: XCTestCase {
    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows.removeAll()
    }

    func testTopIsTheFragmentAtTheVisibleEdgeNotTheViewportStart() throws {
        let (scrollView, textView) = try makeTextView()
        scroll(scrollView, textView, toY: 40000)

        let viewportStart = try viewportStartOffset(textView)
        let top = try XCTUnwrap(EditorVisibleTop.utf16Offset(in: textView))

        // TextKit's own hit test at the visible edge is the reference answer.
        XCTAssertEqual(top, try hitTestOffset(textView, y: textView.visibleRect.minY + 1))
        // The viewport starts in STTextView's prefetch band, well above the visible top.
        XCTAssertLessThan(lineNumber(textView, viewportStart) + 10, lineNumber(textView, top))
    }

    func testTopAtTheDocumentStartIsTheFirstLine() throws {
        let (_, textView) = try makeTextView()

        XCTAssertEqual(EditorVisibleTop.utf16Offset(in: textView), 0)
    }

    func testScrollSyncReportsTheVisibleTopLine() async throws {
        let (scrollView, textView) = try makeTextView()
        let proxy = EditorScrollProxy()
        var lines: [Int] = []
        proxy.onScrollIntent = { intent in
            if case let .viewportChanged(line) = intent { lines.append(line) }
        }
        proxy.attach(to: textView)

        scroll(scrollView, textView, toY: 40000)
        let expected = try lineNumber(textView, hitTestOffset(textView, y: textView.visibleRect.minY + 1))
        for _ in 0 ..< 20 where lines.last != expected {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(lines.last, expected)
    }

    /// STTextView lays out half a screen beyond each edge, so a few lines of scrolling leave the
    /// laid-out range as it is. The preview still has to follow.
    func testSmallScrollsReportEachNewTopLineThroughTheCoordinator() async throws {
        let (scrollView, textView) = try makeTextView()
        let coordinator = MarkdownTextViewCoordinator(
            text: .constant(textView.text ?? ""), selection: .constant(NSRange(location: 0, length: 0))
        )
        let proxy = EditorScrollProxy()
        var lines: [Int] = []
        proxy.onScrollIntent = { intent in
            if case let .viewportChanged(line) = intent { lines.append(line) }
        }
        coordinator.attachScrollProxy(proxy, to: textView)
        coordinator.attachVisibleRangeReporter({ _ in }, to: textView)

        for step in 1 ... 5 {
            scroll(scrollView, textView, toY: CGFloat(step) * 40)
            let expected = try lineNumber(textView, hitTestOffset(textView, y: textView.visibleRect.minY + 1))
            for _ in 0 ..< 20 where lines.last != expected {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(lines.last, expected, "scroll step \(step)")
        }
    }

    /// Scroll sync follows the visible top only. The caret line also went out, so the
    /// preview got two targets per keystroke and showed both, one frame apart.
    func testSelectionChangeDoesNotReportTheCaretLine() throws {
        let (_, textView) = try makeTextView()
        let source = textView.text ?? ""
        let coordinator = MarkdownTextViewCoordinator(
            text: .constant(source),
            selection: .constant(NSRange(location: 0, length: 0))
        )
        let proxy = EditorScrollProxy()
        var lines: [Int] = []
        proxy.onScrollIntent = { intent in
            if case let .viewportChanged(line) = intent { lines.append(line) }
        }
        coordinator.attachScrollProxy(proxy, to: textView)
        lines.removeAll()

        // Line 10 is on screen, so the viewport stays where it is.
        let caret = (source as NSString).range(of: "Line 10 of").location
        textView.textSelection = NSRange(location: caret, length: 0)
        coordinator.textViewDidChangeSelection(Notification(
            name: STTextView.didChangeSelectionNotification,
            object: textView
        ))

        XCTAssertFalse(lines.contains(10), "\(lines)")
    }

    func testPreviewScrollPutsTheLineAtTheVisibleTopInBothDirections() throws {
        let (_, textView) = try makeTextView()
        let proxy = EditorScrollProxy()
        proxy.attach(to: textView)

        // Downwards, far outside the laid-out viewport; then upwards; then one line on.
        for line in [3000, 1500, 1501] {
            proxy.scrollToLine(line)
            textView.layoutSubtreeIfNeeded()

            let top = try XCTUnwrap(EditorVisibleTop.utf16Offset(in: textView))
            XCTAssertEqual(try lineNumber(textView, top), line)
        }
    }

    func testPreviewScrollBackToTheFirstLineReachesTheDocumentStart() throws {
        let (scrollView, textView) = try makeTextView()
        let proxy = EditorScrollProxy()
        proxy.attach(to: textView)

        for line in [5999, 1, 40, 1] {
            proxy.scrollToLine(line)
            textView.layoutSubtreeIfNeeded()
        }

        XCTAssertEqual(scrollView.contentView.bounds.minY, 0, accuracy: 0.5)
        let top = try XCTUnwrap(EditorVisibleTop.utf16Offset(in: textView))
        XCTAssertEqual(try lineNumber(textView, top), 1)
    }

    func testPreviewScrollNearTheDocumentEndStopsAtTheLastScreen() throws {
        let (scrollView, textView) = try makeTextView()
        let proxy = EditorScrollProxy()
        proxy.attach(to: textView)

        proxy.scrollToLine(5999)
        textView.layoutSubtreeIfNeeded()

        let clipView = scrollView.contentView
        XCTAssertEqual(clipView.bounds.maxY, textView.frame.maxY, accuracy: 1)
    }

    private func makeTextView() throws -> (scrollView: NSScrollView, textView: MarkdownSTTextView) {
        let frame = NSRect(x: 0, y: 0, width: 700, height: 800)
        let scrollView = MarkdownSTTextView.scrollableTextView(frame: frame)
        let textView = try XCTUnwrap(scrollView.documentView as? MarkdownSTTextView)
        textView.font = MarkdownSyntaxHighlighter.defaultFont
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        window.orderFront(nil)
        windows.append(window)
        textView.text = (1 ... 6000).map { "Line \($0) of the scroll sync fixture.\n" }.joined()
        textView.layoutSubtreeIfNeeded()
        return (scrollView, textView)
    }

    private func scroll(_ scrollView: NSScrollView, _ textView: STTextView, toY y: CGFloat) {
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        textView.layoutSubtreeIfNeeded()
    }

    private func viewportStartOffset(_ textView: STTextView) throws -> Int {
        let range = try XCTUnwrap(textView.textLayoutManager.textViewportLayoutController.viewportRange)
        let contentManager = textView.textContentManager
        return contentManager.offset(from: contentManager.documentRange.location, to: range.location)
    }

    private func hitTestOffset(_ textView: STTextView, y: CGFloat) throws -> Int {
        let fragment = try XCTUnwrap(textView.textLayoutManager.textLayoutFragment(for: CGPoint(x: 1, y: y)))
        let contentManager = textView.textContentManager
        return contentManager.offset(from: contentManager.documentRange.location, to: fragment.rangeInElement.location)
    }

    private func lineNumber(_ textView: STTextView, _ offset: Int) -> Int {
        let text = (textView.text ?? "") as NSString
        return text.substring(to: offset).components(separatedBy: "\n").count
    }
}
