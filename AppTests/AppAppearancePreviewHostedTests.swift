import AppKit
@testable import Plainsong
import WebKit
import XCTest

/// The preview's Automatic theme reads `prefers-color-scheme`, which the live `WKWebView`
/// takes from its effective appearance: the app appearance must reach it.
@MainActor
extension EditorFindHostedGateTests {
    func testAppAppearanceReachesTheLivePreviewColorScheme() async throws {
        let previousAppearance = NSApp.appearance
        defer { NSApp.appearance = previousAppearance }

        let fixture = try makeWorkspaceFixture(files: ["post.md": "# Title\n\nBody text\n"])
        let appState = fixture.appState
        XCTAssertEqual(appState.preferences.previewTheme, .system)
        appState.setLayoutMode(.sourcePreview)
        appState.openExternalFile(fixture.root)
        try await waitUntil("workspace document opens in source and preview") {
            appState.shownSession.fileURL?.lastPathComponent == "post.md" && appState.isPreviewVisible
        }
        let host = makeWorkspaceHost(appState: appState)
        registerTeardown(host: host, fixture: fixture)
        let webView = try await waitForView(WKWebView.self, in: host.window)
        try await waitUntil("live preview renders the heading", timeout: 8) {
            try await webView.evaluateJavaScriptReply("document.querySelector('h1') !== null") as? Bool == true
        }

        let controller = AppAppearanceController()
        controller.bind(to: appState.preferences)
        let probe = """
        [matchMedia('(prefers-color-scheme: dark)').matches, getComputedStyle(document.body).color]
        """

        appState.preferences.setAppAppearance(.dark)
        XCTAssertEqual(NSApp.appearance?.name, .darkAqua)
        try await waitUntil("preview reports the dark color scheme") {
            try await (webView.evaluateJavaScriptReply(probe) as? [Any])?.first as? Bool == true
        }
        let darkReply = try await webView.evaluateJavaScriptReply(probe) as? [Any]
        let darkText = try XCTUnwrap(darkReply?.last as? String)

        appState.preferences.setAppAppearance(.light)
        XCTAssertEqual(NSApp.appearance?.name, .aqua)
        try await waitUntil("preview reports the light color scheme") {
            try await (webView.evaluateJavaScriptReply(probe) as? [Any])?.first as? Bool == false
        }
        let lightReply = try await webView.evaluateJavaScriptReply(probe) as? [Any]
        let lightText = try XCTUnwrap(lightReply?.last as? String)
        XCTAssertNotEqual(darkText, lightText, "Automatic preview text color follows the app appearance")

        appState.preferences.setAppAppearance(.system)
        XCTAssertNil(NSApp.appearance)
    }
}
