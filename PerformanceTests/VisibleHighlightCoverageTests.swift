import AppKit
@testable import EditorKit
@testable import Plainsong
import SwiftUI
import XCTest

/// Every visible line of a file is highlighted after it opens, without a key or a scroll.
@MainActor
final class VisibleHighlightCoverageTests: XCTestCase {
    func testVisibleLinesAreHighlightedWithoutFurtherInput() async throws {
        let line = "Same **bold words** and `inline code` with a [link](https://example.com) and more plain words to fill it.\n"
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
        for (index, height) in [(1, 700), (2, 1500), (3, 500)] {
            window.setContentSize(NSSize(width: 1400, height: height))
            let file = directory.appendingPathComponent("\(index).md")
            // Each file differs from the last in every line, or the editor keeps the text it has.
            let source = String(repeating: line.replacingOccurrences(of: "Same", with: "Num\(index)"), count: 4000)
            try source.write(to: file, atomically: true, encoding: .utf8)
            try app.appState.open(url: file, rememberAsLastOpened: false, preserveWorkspace: false)
            try await assertVisibleLinesBecomeHighlighted(
                in: host.view, start: "Num\(index)", line: line, "open at height \(height)"
            )
        }
    }

    private func assertVisibleLinesBecomeHighlighted(
        in root: NSView, start: String, line: String, _ label: String
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        var plainLines = [0]
        while !plainLines.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            root.layoutSubtreeIfNeeded()
            plainLines = try visiblePlainLines(in: root, start: start, line: line)
        }
        XCTAssertEqual(plainLines, [], "visible lines without highlighting, \(label)")
    }

    /// Visible lines whose bold text still looks like the never-highlighted end of the document.
    private func visiblePlainLines(in root: NSView, start: String, line: String) throws -> [Int] {
        guard let view = find(in: root), let storage = MarkdownTextView.textStorage(of: view),
              storage.string.hasPrefix(start), let visible = MarkdownTextView.visibleTextRange(of: view),
              visible.length > line.utf16.count * 5
        else { return [-1] }
        let length = line.utf16.count, bold = 8
        let plain = storage.attributes(at: storage.length - length + bold, effectiveRange: nil) as NSDictionary
        return (visible.location / length ..< NSMaxRange(visible) / length).filter { index in
            (storage.attributes(at: index * length + bold, effectiveRange: nil) as NSDictionary).isEqual(plain)
        }
    }

    private func find(in view: NSView) -> MarkdownSTTextView? {
        if let found = view as? MarkdownSTTextView { return found }
        for child in view.subviews {
            if let found = find(in: child) { return found }
        }
        return nil
    }
}
