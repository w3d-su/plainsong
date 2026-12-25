import SwiftUI
@preconcurrency import WebKit

#if os(macOS)
    public typealias PreviewPlatformView = NSView
    private typealias PreviewPlatformRepresentable = NSViewRepresentable
#else
    public typealias PreviewPlatformView = UIView
    private typealias PreviewPlatformRepresentable = UIViewRepresentable
#endif

public struct MarkdownPreviewWebView: PreviewPlatformRepresentable {
    private let controller: PreviewController

    public init(controller: PreviewController) {
        self.controller = controller
    }

    #if os(macOS)
        public func makeNSView(context _: Context) -> PreviewWebHostView {
            PreviewWebHostView(webView: controller.webView)
        }

        public func updateNSView(_ nsView: PreviewWebHostView, context _: Context) {
            nsView.attach(webView: controller.webView)
        }
    #else
        public func makeUIView(context _: Context) -> PreviewWebHostView {
            PreviewWebHostView(webView: controller.webView)
        }

        public func updateUIView(_ uiView: PreviewWebHostView, context _: Context) {
            uiView.attach(webView: controller.webView)
        }
    #endif
}

public final class PreviewWebHostView: PreviewPlatformView {
    private weak var hostedWebView: WKWebView?

    init(webView: WKWebView) {
        super.init(frame: .zero)
        #if os(macOS)
            wantsLayer = true
        #else
            backgroundColor = .clear
        #endif
        attach(webView: webView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    #if os(macOS)
        override public var isFlipped: Bool {
            true
        }

        override public func layout() {
            super.layout(); hostedWebView?.frame = bounds
        }
    #else
        override public var intrinsicContentSize: CGSize {
            CGSize(width: 320, height: 240)
        }

        override public func layoutSubviews() {
            super.layoutSubviews(); hostedWebView?.frame = bounds
        }
    #endif

    public func attach(webView: WKWebView) {
        guard hostedWebView !== webView || webView.superview !== self else { return }
        hostedWebView?.removeFromSuperview()
        hostedWebView = webView
        webView.removeFromSuperview()
        webView.frame = bounds
        #if os(macOS)
            webView.autoresizingMask = [.width, .height]
            addSubview(webView)
            needsLayout = true
        #else
            webView.translatesAutoresizingMaskIntoConstraints = true
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(webView)
            setNeedsLayout()
        #endif
    }
}
