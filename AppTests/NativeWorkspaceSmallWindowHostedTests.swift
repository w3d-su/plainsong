import AppKit
import EditorKit
@testable import Plainsong
import WebKit
import XCTest

/// The workspace window has no minimum size of its own (it was 780/841 × 420 pt). A window
/// far below that keeps the requested size, and the squeezed panes stay inside it.
@MainActor
extension EditorFindHostedGateTests {
    /// 330 pt leaves a 73 pt document column, narrower than the jump bar's own minimum, so
    /// this also covers chrome rows on the shell macOS 15 CI runs.
    func testSmallWindowKeepsItsSizeOnFixedShell() async throws {
        try await checkSmallWindow(shell: .fixed, size: NSSize(width: 330, height: 240))
    }

    func testSmallWindowKeepsItsSizeOnSplitShell() async throws {
        guard #available(macOS 27.0, *) else { throw XCTSkip("Split shell is gated to macOS 27+") }
        try await checkSmallWindow(shell: .split, size: NSSize(width: 400, height: 240))
    }

    private func checkSmallWindow(shell: WorkspaceShell, size requested: NSSize) async throws {
        let fixture = try makeWorkspaceFixture(files: ["post.md": "# Layout\n\n**hello**"])
        let state = fixture.appState
        state.openExternalFile(fixture.root)
        try await waitUntil("small-window fixture opens") { state.shownSession.fileURL != nil }
        state.setLayoutMode(.sourcePreview)
        let setting = NativeInspectorIntent(true)
        let host = makeNativeLayoutHost(appState: state, shell: shell, setting: setting)
        registerTeardown(host: host, fixture: fixture)
        // The production accessor's deferred pass, where a window floor would be installed,
        // gives the window its identifier.
        try await waitUntil("window accessor ran") {
            host.window.identifier == AppState.exportHTMLWorkspaceWindowIdentifier
        }
        // Set explicitly, like the other inspector waits: the CI runner's 1024 pt screen
        // constrains the host's initial frame below the width the inspector needs.
        host.window.setContentSize(NSSize(width: 1280, height: 680))
        try await waitUntil("inspector shown at full size") {
            host.hostingView.layoutSubtreeIfNeeded()
            return self.layoutFrame("inspector", in: host.window) != nil
        }
        assertNoWindowFloor(host.window, below: requested)

        host.window.setContentSize(requested)
        try await waitUntil("small window settles") {
            host.hostingView.layoutSubtreeIfNeeded()
            let bounds = host.hostingView.bounds
            guard abs(bounds.width - requested.width) <= 0.5, abs(bounds.height - requested.height) <= 0.5,
                  self.layoutFrame("inspector", in: host.window) == nil,
                  let document = self.layoutFrame("document", in: host.window),
                  let preview = self.layoutFrame("preview", in: host.window) else { return false }
            return abs(document.height - bounds.height) <= 0.5 && abs(preview.maxX - bounds.width) <= 0.5
        }
        let label = "shell=\(shell) bounds=\(host.hostingView.bounds)"
        // setContentSize bypasses AppKit's resize clamp, so check the clamp itself, also after
        // the accessor's passes for the resize.
        assertNoWindowFloor(host.window, below: requested)
        XCTAssertTrue(setting.value, "Automatic collapse must never persist itself")
        try await assertNativeLayout(in: host.window, preview: true)

        let bounds = try XCTUnwrap(host.window.contentView).bounds
        let document = try XCTUnwrap(layoutFrame("document", in: host.window))
        let editor = try XCTUnwrap(layoutFrame("editor", in: host.window))
        let preview = try XCTUnwrap(layoutFrame("preview", in: host.window))
        // The jump bar is wider than this column. It stays leading-aligned (its overflow is
        // clipped at the trailing edge), and the panes keep the column's edges.
        let jumpBar = try XCTUnwrap(layoutFrame("jumpBar", in: host.window))
        XCTAssertGreaterThan(jumpBar.width, document.width + 0.5, "Not narrow enough to overflow: \(label)")
        XCTAssertEqual(jumpBar.minX, document.minX, accuracy: 0.5, "jumpBar=\(jumpBar) \(label)")
        XCTAssertEqual(editor.minX, document.minX, accuracy: 0.5, label)
        XCTAssertEqual(preview.maxX, document.maxX, accuracy: 0.5, label)
        for (name, frame) in [("editor", editor), ("preview", preview)] {
            XCTAssertGreaterThan(frame.width, 0, "\(name): \(label)")
            XCTAssertGreaterThan(frame.height, 0, "\(name): \(label)")
            XCTAssertGreaterThanOrEqual(frame.minY, -0.5, "\(name): \(label)")
            XCTAssertLessThanOrEqual(frame.maxY, bounds.height + 0.5, "\(name): \(label)")
        }
        // The hosted AppKit views, not just their panes, must fit in both axes: a larger
        // view is centered in its pane and cropped.
        let textView = try XCTUnwrap(firstDescendant(of: NSView.self, in: host.window.contentView, where: {
            $0.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier
        }))
        let scrollView = try XCTUnwrap(textView.enclosingScrollView)
        assertFrame(scrollView, matches: editor, in: host.window, label: "editor scroll view: \(label)")
        let webView = try XCTUnwrap(
            firstDescendant(of: WKWebView.self, in: host.window.contentView, where: { $0.window != nil })
        )
        assertFrame(webView, matches: preview, in: host.window, label: "web view: \(label)")
    }

    /// `contentMinSize` is a content size, but `minSize` is a frame size that includes the title
    /// bar, so it is compared with the frame that holds `size` as its content.
    private func assertNoWindowFloor(_ window: NSWindow, below size: NSSize) {
        let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size)).size
        let detail = "contentMinSize=\(window.contentMinSize) minSize=\(window.minSize) frame=\(frame)"
        XCTAssertLessThanOrEqual(window.contentMinSize.width, size.width, detail)
        XCTAssertLessThanOrEqual(window.contentMinSize.height, size.height, detail)
        XCTAssertLessThanOrEqual(window.minSize.width, frame.width, detail)
        XCTAssertLessThanOrEqual(window.minSize.height, frame.height, detail)
    }

    private func assertFrame(_ view: NSView, matches pane: NSRect, in window: NSWindow, label: String) {
        let frame = view.convert(view.bounds, to: window.contentView)
        let detail = "\(label) view=\(frame) pane=\(pane)"
        XCTAssertEqual(frame.minX, pane.minX, accuracy: 0.5, detail)
        XCTAssertEqual(frame.minY, pane.minY, accuracy: 0.5, detail)
        XCTAssertEqual(frame.width, pane.width, accuracy: 0.5, detail)
        XCTAssertEqual(frame.height, pane.height, accuracy: 0.5, detail)
    }
}
