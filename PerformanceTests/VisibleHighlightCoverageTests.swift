import AppKit
@testable import EditorKit
@testable import Plainsong
import SwiftUI
import XCTest

/// The coordinator highlights by itself, so nothing else renews the visible range after a file opens.
@MainActor
final class VisibleHighlightCoverageTests: XCTestCase {
    func testVisibleLinesAreHighlightedWithoutFurtherInput() async throws {
        let line = "Some **bold words** and `inline code` with a [link](https://example.com) and more plain words to fill it.\n"
        let source = String(repeating: line, count: 4000)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try EditorFindPerformanceSupport.makeAppHarness(fixtureText: "", opensFind: false)
        defer { app.cleanUp() }
        let root = WorkspaceWindow(inspectorIntentOverride: .constant(false)).environmentObject(app.appState)
        let host = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1400, height: 700))
        window.makeKeyAndOrderFront(nil)
        defer { window.contentViewController = nil; window.close(); app.appState.closeWorkspace() }
        for (index, height) in [(1, 700), (2, 700), (3, 1500)] {
            window.setContentSize(NSSize(width: 1400, height: height))
            let file = directory.appendingPathComponent("\(index).md")
            try source.write(to: file, atomically: true, encoding: .utf8)
            try app.appState.open(url: file, rememberAsLastOpened: false, preserveWorkspace: false)
            try await assertVisibleLinesBecomeHighlighted(in: host.view, line: line, "open at height \(height)")
        }
        window.setContentSize(NSSize(width: 1400, height: 400))
        try await assertVisibleLinesBecomeHighlighted(in: host.view, line: line, "after shrinking")
        window.setContentSize(NSSize(width: 1900, height: 1500))
        try await assertVisibleLinesBecomeHighlighted(in: host.view, line: line, "after growing")
    }

    private func assertVisibleLinesBecomeHighlighted(in root: NSView, line: String, _ label: String) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        var plainLines = [0]
        while !plainLines.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            root.layoutSubtreeIfNeeded()
            plainLines = try visiblePlainLines(in: root, line: line)
        }
        XCTAssertEqual(plainLines, [], "visible lines without highlighting, \(label)")
    }

    /// Visible lines whose bold text still looks like the never-highlighted end of the document.
    private func visiblePlainLines(in root: NSView, line: String) throws -> [Int] {
        guard let view = find(in: root), let storage = MarkdownTextView.textStorage(of: view),
              let visible = MarkdownTextView.visibleTextRange(of: view), visible.length > line.utf16.count * 5
        else { return [-1] }
        let length = line.utf16.count, bold = 8
        let plain = storage.attributes(at: storage.length - length + bold, effectiveRange: nil) as NSDictionary
        return (visible.location / length ..< NSMaxRange(visible) / length).filter { index in
            (storage.attributes(at: index * length + bold, effectiveRange: nil) as NSDictionary).isEqual(plain)
        }
    }

    private func find(in view: NSView) -> MarkdownSTTextView? {
        (view as? MarkdownSTTextView) ?? view.subviews.lazy.compactMap { self.find(in: $0) }.first
    }
}
