import WebKit
#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

enum PreviewPlatform {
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

    /// macOS only: whether WebKit paints its white or dark page base behind the document.
    /// The page's own CSS background still paints either way (body backgrounds propagate to
    /// the canvas), so built-in themes look the same; only a transparent page lets the window
    /// behind it show through. WKWebView has no public macOS API for this, and the
    /// `drawsBackground` key is the one WebKit answers. An unknown key is left alone.
    @MainActor
    static func setDrawsPageBackground(_ draws: Bool, on webView: WKWebView) {
        #if os(macOS)
            guard answersDrawsBackground(webView), drawsPageBackground(webView) != draws else { return }
            webView.setValue(draws, forKey: "drawsBackground")
        #endif
    }

    @MainActor
    static func drawsPageBackground(_ webView: WKWebView) -> Bool {
        #if os(macOS)
            guard answersDrawsBackground(webView) else { return true }
            return (webView.value(forKey: "drawsBackground") as? Bool) ?? true
        #else
            return true
        #endif
    }

    /// macOS only: shows or hides the web view by opacity. It stays in its window, so
    /// WebKit keeps loading and painting the page behind the zero opacity.
    @MainActor
    static func setPageShown(_ shown: Bool, on webView: WKWebView) {
        #if os(macOS)
            let alpha: CGFloat = shown ? 1 : 0
            guard webView.alphaValue != alpha else { return }
            webView.alphaValue = alpha
        #endif
    }

    @MainActor
    static func isPageShown(_ webView: WKWebView) -> Bool {
        #if os(macOS)
            webView.alphaValue > 0
        #else
            true
        #endif
    }

    #if os(macOS)
        /// Key-value coding finds `drawsBackground` through either accessor pair.
        @MainActor
        private static func answersDrawsBackground(_ webView: WKWebView) -> Bool {
            let getters = ["drawsBackground", "_drawsBackground"].map(NSSelectorFromString)
            let setters = ["setDrawsBackground:", "_setDrawsBackground:"].map(NSSelectorFromString)
            return getters.contains(where: webView.responds(to:)) && setters.contains(where: webView.responds(to:))
        }
    #endif

    @MainActor
    static func openExternalURL(_ url: URL) {
        #if os(macOS)
            NSWorkspace.shared.open(url)
        #else
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        #endif
    }
}
