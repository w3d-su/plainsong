#if os(macOS)
    import AppKit
    @testable import PreviewKit
    import WebKit
    import XCTest

    /// A transparent page theme (a glass theme) turns off WebKit's own base background so the
    /// backdrop behind the pane shows through; every other theme keeps it.
    ///
    /// macOS only: iOS web views are already transparent, `setDrawsBaseBackground` does
    /// nothing there, and the app-hosted `IOSPreviewTests` target compiles this directory.
    @MainActor
    final class PreviewTransparentThemeTests: XCTestCase {
        func testOnlyTheTransparentThemeStopsPaintingTheBaseBackground() {
            let controller = PreviewController(previewIndexURL: nil)
            defer { controller.shutdownForTesting() }
            // macOS `WKWebView.isOpaque` reports whether WebKit paints its base background.
            XCTAssertTrue(controller.webView.isOpaque, "WebKit paints a base background by default")
            XCTAssertTrue(
                controller.webView.responds(to: NSSelectorFromString("_setDrawsBackground:")),
                "this WebKit still answers the key; without it a glass theme falls back to an opaque page"
            )

            for theme in ["glacier-glass", "dusk-glass", "frosted-glass"] {
                controller.setTheme(theme)
                XCTAssertFalse(controller.webView.isOpaque, theme)
                controller.setTheme("system")
                XCTAssertTrue(controller.webView.isOpaque, "\(theme) then system")
            }
            controller.setTheme("frosted-glass")

            for theme in ["dark", "light", "system"] {
                controller.setTheme(theme)
                XCTAssertTrue(controller.webView.isOpaque, theme)
            }
        }

        func testTransparentThemesNameOnlyTheGlassThemes() {
            XCTAssertEqual(PreviewPlatform.transparentPageThemes, ["glacier-glass", "dusk-glass", "frosted-glass"])
        }
    }
#endif
