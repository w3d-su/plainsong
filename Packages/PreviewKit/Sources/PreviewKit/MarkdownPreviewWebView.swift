import SwiftUI
@preconcurrency import WebKit

#if os(macOS)

    public struct MarkdownPreviewWebView: NSViewRepresentable {
        private let controller: PreviewController

        public init(controller: PreviewController) {
            self.controller = controller
        }

        public func makeNSView(context _: Context) -> PreviewWebHostView {
            let view = PreviewWebHostView(webView: controller.webView)
            view.undoRouting = controller
            return view
        }

        public func updateNSView(_ nsView: PreviewWebHostView, context _: Context) {
            nsView.attach(webView: controller.webView)
            nsView.undoRouting = controller
        }
    }

    /// Where undo asked for in the preview goes while its text can be edited
    /// (`docs/preview-text-editing-design.md` §2.8).
    @MainActor
    protocol PreviewUndoRouting: AnyObject {
        /// The undo stack source edits are steps of, or nil while text editing is off.
        var textEditUndoManager: UndoManager? { get }
    }

    public final class PreviewWebHostView: NSView {
        private weak var hostedWebView: WKWebView?
        weak var undoRouting: (any PreviewUndoRouting)?
        /// What WebKit registers for a composition it applied. Nothing undoes from it: the
        /// source would not change with the page.
        private let webKitUndoSink = UndoManager()

        private var routedUndoManager: UndoManager? {
            undoRouting?.textEditUndoManager
        }

        /// `WKWebView` takes its undo manager from the responder chain.
        override public var undoManager: UndoManager? {
            guard routedUndoManager != nil else { return super.undoManager }
            webKitUndoSink.removeAllActions()
            return webKitUndoSink
        }

        /// The web view does not respond to `undo:`, so the action reaches this view before
        /// the window, whose own undo stack has none of the source's steps.
        override public func responds(to selector: Selector!) -> Bool {
            if selector == #selector(undo(_:)) || selector == #selector(redo(_:)) {
                // AppKit asks on the main thread; older SDKs do not say so.
                return MainActor.assumeIsolated { routedUndoManager != nil }
            }
            return super.responds(to: selector)
        }

        @objc func undo(_: Any?) {
            guard let manager = routedUndoManager, manager.canUndo else { return }
            manager.undo()
        }

        @objc func redo(_: Any?) {
            guard let manager = routedUndoManager, manager.canRedo else { return }
            manager.redo()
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

        override public var intrinsicContentSize: NSSize {
            NSSize(width: 320, height: 240)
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

    extension PreviewWebHostView: NSUserInterfaceValidations {
        public func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
            guard let manager = routedUndoManager else { return false }
            let isUndo = item.action == #selector(undo(_:))
            guard isUndo || item.action == #selector(redo(_:)) else { return false }
            (item as? NSMenuItem)?.title = isUndo ? manager.undoMenuItemTitle : manager.redoMenuItemTitle
            return isUndo ? manager.canUndo : manager.canRedo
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
