import SwiftUI
@preconcurrency import WebKit

#if os(macOS)

    public struct MarkdownPreviewWebView: NSViewRepresentable {
        private let controller: PreviewController
        private let undoTarget: (@MainActor (NSWindow) -> NSResponder?)?

        public init(controller: PreviewController, undoTarget: (@MainActor (NSWindow) -> NSResponder?)? = nil) {
            self.controller = controller
            self.undoTarget = undoTarget
        }

        public func makeNSView(context _: Context) -> PreviewWebHostView {
            let host = PreviewWebHostView(webView: controller.webView)
            host.undoTarget = undoTarget
            return host
        }

        public func updateNSView(_ nsView: PreviewWebHostView, context _: Context) {
            nsView.attach(webView: controller.webView)
            nsView.undoTarget = undoTarget
        }
    }

    /// Hosts the controller's web view. It reports no intrinsic size (NSView's default): the
    /// workspace window has no minimum, so a pane narrower than a fixed intrinsic width would
    /// hold the page wider than the pane and crop its leading edge. The pane's frame alone
    /// sizes the page.
    public final class PreviewWebHostView: NSView {
        private weak var hostedWebView: WKWebView?
        fileprivate var undoTarget: (@MainActor (NSWindow) -> NSResponder?)?

        /// Leave validation, action titles and delivery to the same responder as in Source.
        override public func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
            if action == Selector(("undo:")) || action == Selector(("redo:")),
               let window, window.isKeyWindow,
               let webView = hostedWebView, webView.superview === self,
               let focus = window.firstResponder as? NSView,
               focus === webView || focus.isDescendant(of: webView),
               let target = undoTarget?(window), target.responds(to: action)
            {
                return target
            }
            return super.supplementalTarget(forAction: action, sender: sender)
        }

        init(webView: WKWebView) {
            super.init(frame: .zero)
            wantsLayer = true
            attach(webView: webView)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            nil
        }

        override public var isFlipped: Bool {
            true
        }

        public func attach(webView: WKWebView) {
            guard hostedWebView !== webView || webView.superview !== self else { return }

            hostedWebView?.removeFromSuperview()
            hostedWebView = webView
            webView.removeFromSuperview()
            webView.frame = bounds
            webView.autoresizingMask = [.width, .height]
            addSubview(webView)
            needsLayout = true
        }

        override public func layout() {
            super.layout()
            hostedWebView?.frame = bounds
        }
    }

#else

    public struct MarkdownPreviewWebView: UIViewRepresentable {
        private let controller: PreviewController

        public init(controller: PreviewController) {
            self.controller = controller
        }

        public func makeUIView(context _: Context) -> PreviewWebHostView {
            PreviewWebHostView(webView: controller.webView)
        }

        public func updateUIView(_ uiView: PreviewWebHostView, context _: Context) {
            uiView.attach(webView: controller.webView)
        }
    }

    public final class PreviewWebHostView: UIView {
        private weak var hostedWebView: WKWebView?

        init(webView: WKWebView) {
            super.init(frame: .zero)
            backgroundColor = .clear
            attach(webView: webView)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            nil
        }

        override public var intrinsicContentSize: CGSize {
            CGSize(width: 320, height: 240)
        }

        public func attach(webView: WKWebView) {
            guard hostedWebView !== webView || webView.superview !== self else { return }

            hostedWebView?.removeFromSuperview()
            hostedWebView = webView
            webView.removeFromSuperview()
            webView.translatesAutoresizingMaskIntoConstraints = true
            webView.frame = bounds
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(webView)
            setNeedsLayout()
        }

        override public func layoutSubviews() {
            super.layoutSubviews()
            hostedWebView?.frame = bounds
        }
    }

#endif
