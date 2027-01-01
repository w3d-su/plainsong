import AppKit
@testable import EditorKit
@testable import Plainsong
import SwiftUI
import XCTest

/// Every visible line of a file is highlighted after it opens, without a key or a scroll.
@MainActor
final class VisibleHighlightCoverageTests: XCTestCase {
    func testVisibleLinesAreHighlightedWithoutFurtherInput() async throws {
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
            let line = "Num\(index) **bold words** and `inline code` with a [link](https://example.com)"
                + " and more plain words to fill it.\n"
            let source = String(repeating: line, count: 4000)
            try source.write(to: file, atomically: true, encoding: .utf8)
            try app.appState.open(url: file, rememberAsLastOpened: false, preserveWorkspace: false)
            try await assertVisibleLinesBecomeHighlighted(in: host.view, line: line, "open at height \(height)")
        }
    }

    func testBoldCoverageRequiresBoldEvenOnAPartiallyVisibleLastLine() throws {
        let line = "Check **bold words**\n"
        let length = line.utf16.count
        let storage = NSMutableAttributedString(string: String(repeating: line, count: 3))
        let words = try NSRange(XCTUnwrap(line.range(of: "bold words")), in: line)
        let bold = NSFont.monospacedSystemFont(ofSize: 13, weight: .bold)
        for index in 0 ..< 3 {
            let range = NSRange(location: index * length + words.location, length: words.length)
            storage.addAttribute(.font, value: bold, range: range)
        }
        let partial = NSRange(location: 0, length: length + 1)
        XCTAssertEqual(try linesMissingBold(in: storage, visible: partial, line: line), [])

        let second = NSRange(location: length + words.location, length: words.length)
        let regular = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        storage.setAttributes([.font: regular, .foregroundColor: NSColor.systemRed], range: second)
        XCTAssertEqual(try linesMissingBold(in: storage, visible: partial, line: line), [1])
        let firstOnly = NSRange(location: 0, length: length)
        XCTAssertEqual(try linesMissingBold(in: storage, visible: firstOnly, line: line), [])
    }

    private func assertVisibleLinesBecomeHighlighted(
        in root: NSView, line: String, _ label: String
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        var missing: [Int]?
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            root.layoutSubtreeIfNeeded()
            guard let view = find(in: root), let storage = MarkdownTextView.textStorage(of: view),
                  storage.string.hasPrefix(line), let visible = MarkdownTextView.visibleTextRange(of: view),
                  visible.length > line.utf16.count * 5
            else { continue }
            let lines = try linesMissingBold(in: storage, visible: visible, line: line)
            if lines.isEmpty { return }
            missing = lines
        }
        guard let missing else { return XCTFail("No visible range for the opened file, \(label)") }
        XCTFail("Visible lines missing bold text: \(missing), \(label)")
    }

    private func linesMissingBold(in storage: NSAttributedString, visible: NSRange, line: String) throws -> [Int] {
        guard visible.length > 0 else { return [] }
        let length = line.utf16.count
        let words = try NSRange(XCTUnwrap(line.range(of: "bold words")), in: line)
        let first = visible.location / length
        let last = (NSMaxRange(visible) - 1) / length
        return (first ... last).filter { index in
            let start = index * length + words.location
            let end = start + words.length
            guard end <= storage.length else { return true }
            return (start ..< end).contains { offset in
                let font = storage.attribute(.font, at: offset, effectiveRange: nil) as? NSFont
                return font?.fontDescriptor.symbolicTraits.contains(.bold) != true
            }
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
