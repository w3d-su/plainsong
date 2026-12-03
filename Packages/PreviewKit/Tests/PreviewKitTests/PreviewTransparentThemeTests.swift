import AppKit
@testable import PreviewKit
import WebKit
import XCTest

/// A transparent page theme (Prism Glass) turns off WebKit's own base background so the
/// backdrop behind the pane shows through; every other theme keeps it.
@MainActor
final class PreviewTransparentThemeTests: XCTestCase {
    func testOnlyTheTransparentThemeStopsPaintingTheBaseBackground() {
        let controller = PreviewController(previewIndexURL: nil)
        defer { controller.shutdownForTesting() }
        // macOS `WKWebView.isOpaque` reports whether WebKit paints its base background.
        XCTAssertTrue(controller.webView.isOpaque, "WebKit paints a base background by default")
        XCTAssertTrue(
            controller.webView.responds(to: NSSelectorFromString("_setDrawsBackground:")),
            "this WebKit still answers the key; without it Prism Glass falls back to an opaque page"
        )

        controller.setTheme("prism-glass")
        XCTAssertFalse(controller.webView.isOpaque)

        for theme in ["dark", "light", "system"] {
            controller.setTheme(theme)
            XCTAssertTrue(controller.webView.isOpaque, theme)
        }
    }

    func testTransparentThemesNameOnlyPrismGlass() {
        XCTAssertEqual(PreviewPlatform.transparentPageThemes, ["prism-glass"])
    }
}
