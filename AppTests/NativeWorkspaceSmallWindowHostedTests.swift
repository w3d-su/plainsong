import AppKit
@testable import Plainsong
import WebKit
import XCTest

/// The workspace window has no minimum size of its own (it was 780/841 × 420 pt). A window
/// far below that keeps the requested size, and the squeezed panes stay inside it.
@MainActor
extension EditorFindHostedGateTests {
    func testSmallWindowKeepsItsSizeOnFixedShell() async throws {
        try await checkSmallWindow(shell: .fixed)
    }

    func testSmallWindowKeepsItsSizeOnSplitShell() async throws {
        guard #available(macOS 27.0, *) else { throw XCTSkip("Split shell is gated to macOS 27+") }
        try await checkSmallWindow(shell: .split)
    }

    private func checkSmallWindow(shell: WorkspaceShell) async throws {
        let fixture = try makeWorkspaceFixture(files: ["post.md": "# Layout\n\n**hello**"])
        let state = fixture.appState
        state.openExternalFile(fixture.root)
        try await waitUntil("small-window fixture opens") { state.shownSession.fileURL != nil }
        state.setLayoutMode(.sourcePreview)
        let setting = NativeInspectorIntent(true)
        let host = makeNativeLayoutHost(appState: state, shell: shell, setting: setting)
        registerTeardown(host: host, fixture: fixture)
        let requested = NSSize(width: 400, height: 240)
        host.window.setContentSize(requested)
        try await waitUntil("small window settles") {
            host.hostingView.layoutSubtreeIfNeeded()
            return self.layoutFrame("preview", in: host.window) != nil
                && self.layoutFrame("inspector", in: host.window) == nil
        }
        let label = "shell=\(shell) bounds=\(host.hostingView.bounds)"
        XCTAssertEqual(host.hostingView.bounds.width, requested.width, accuracy: 0.5, label)
        XCTAssertEqual(host.hostingView.bounds.height, requested.height, accuracy: 0.5, label)
        XCTAssertTrue(setting.value, "Automatic collapse must never persist itself")
        try await assertNativeLayout(in: host.window, preview: true)
        let bounds = try XCTUnwrap(host.window.contentView).bounds
        for name in ["editor", "preview"] {
            let frame = try XCTUnwrap(layoutFrame(name, in: host.window), name)
            XCTAssertGreaterThan(frame.width, 0, "\(name): \(label)")
            XCTAssertGreaterThan(frame.height, 0, "\(name): \(label)")
            XCTAssertGreaterThanOrEqual(frame.minY, -0.5, "\(name): \(label)")
            XCTAssertLessThanOrEqual(frame.maxY, bounds.height + 0.5, "\(name): \(label)")
        }
        // The page itself, not just its pane, must fit: a wider web view is centered and
        // cropped on both sides.
        let preview = try XCTUnwrap(layoutFrame("preview", in: host.window))
        let webView = try XCTUnwrap(
            firstDescendant(of: WKWebView.self, in: host.window.contentView, where: { $0.window != nil })
        )
        let page = webView.convert(webView.bounds, to: host.window.contentView)
        XCTAssertEqual(page.minX, preview.minX, accuracy: 0.5, "page=\(page) pane=\(preview)")
        XCTAssertEqual(page.width, preview.width, accuracy: 0.5, "page=\(page) pane=\(preview)")
    }
}
