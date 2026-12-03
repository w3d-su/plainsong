public extension PreviewController {
    /// Off lets whatever is behind the preview show through a transparent page, as the
    /// App's ASCII Glass theme needs. On (WebKit's default) for every other theme and for
    /// export, whose controllers never call this. No effect on iOS, whose preview is
    /// already transparent.
    ///
    /// Takes effect once the page is ready. A web view whose base was turned off before
    /// its page loaded never painted that page: the preview stayed blank until its view
    /// was re-attached (2026-12-03). Until then the web view keeps its base and, when the
    /// base is off, is hidden, so its loading page does not flash white over the window.
    /// A page reloaded after a WebContent termination does the same until it is ready.
    func setDrawsPageBackground(_ draws: Bool) {
        requestedDrawsPageBackground = draws
        applyRequestedPageBackground()
    }

    /// Whether WebKit paints its page base now, for tests. Always true on iOS.
    var drawsPageBackground: Bool {
        PreviewPlatform.drawsPageBackground(webView)
    }

    /// Whether the web view is shown now, for tests. Always true on iOS.
    var isPageShown: Bool {
        PreviewPlatform.isPageShown(webView)
    }
}

extension PreviewController {
    func applyRequestedPageBackground() {
        PreviewPlatform.setDrawsPageBackground(isReady ? requestedDrawsPageBackground : true, on: webView)
        PreviewPlatform.setPageShown(isReady || requestedDrawsPageBackground, on: webView)
    }
}
