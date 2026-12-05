import WebKit
#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

enum PreviewPlatform {
    /// Page themes whose stylesheet leaves the page transparent, so a backdrop the App draws
    /// behind the pane shows through: the glass themes (project-reference.md §11).
    static let transparentPageThemes: Set<String> = ["glacier-glass", "dusk-glass", "frosted-glass"]

    @MainActor
    static func configureTransparentBackground(_ webView: WKWebView) {
        #if os(macOS)
            webView.underPageBackgroundColor = .clear
            webView.wantsLayer = true
            webView.layer?.backgroundColor = NSColor.clear.cgColor
        #else
            webView.isOpaque = false
            webView.backgroundColor = .clear
            webView.scrollView.backgroundColor = .clear
            webView.underPageBackgroundColor = .clear
        #endif
    }

    /// Whether WebKit paints its base background (white, or the dark canvas color under
    /// `color-scheme: dark`) beneath the page.
    ///
    /// On macOS a `WKWebView` paints it whatever the page and `underPageBackgroundColor` say,
    /// and no public API turns it off. Only a transparent page theme turns it off, through the
    /// `drawsBackground` key WebKit's `_setDrawsBackground:` answers; every other theme keeps
    /// it, as before. The selector is checked first, so a WebKit without it keeps the opaque
    /// background, on which the theme's text stays readable, instead of raising. iOS web views
    /// are already transparent.
    @MainActor
    static func setDrawsBaseBackground(_ draws: Bool, in webView: WKWebView) {
        #if os(macOS)
            guard webView.responds(to: NSSelectorFromString("_setDrawsBackground:")) else { return }
            webView.setValue(draws, forKey: "drawsBackground")
        #endif
    }

    @MainActor
    static func openExternalURL(_ url: URL) {
        #if os(macOS)
            NSWorkspace.shared.open(url)
        #else
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        #endif
    }
}
