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
            let view = PreviewWebHostView(webView: controller.webView)
            view.undoRouting = controller
            view.undoTarget = undoTarget
            return view
        }

        public func updateNSView(_ nsView: PreviewWebHostView, context _: Context) {
            nsView.attach(webView: controller.webView)
            nsView.undoRouting = controller
            nsView.undoTarget = undoTarget
        }
    }

    /// Where undo asked for in the preview goes while its text can be edited
    /// (`docs/preview-text-editing-design.md` §2.8).
    @MainActor
    protocol PreviewUndoRouting: AnyObject {
        /// Whether the preview's text can be edited. While it can, undo asked for in the
        /// preview is the editor's, and what WebKit registers enters no stack that is used.
        var allowsTextEditing: Bool { get }
        /// The undo stack source edits are steps of, or nil while text editing is off or no
        /// editor shows the preview's document.
        var textEditUndoManager: UndoManager? { get }
    }

    /// Hosts the controller's web view. It reports no intrinsic size (NSView's default): the
    /// workspace window has no minimum, so a pane narrower than a fixed intrinsic width would
    /// hold the page wider than the pane and crop its leading edge. The pane's frame alone
    /// sizes the page.
    public final class PreviewWebHostView: NSView {
        private weak var hostedWebView: WKWebView?
        fileprivate var undoTarget: (@MainActor (NSWindow) -> NSResponder?)?
        weak var undoRouting: (any PreviewUndoRouting)?
        /// What WebKit registers for a composition it applied goes here. Registration is
        /// off, so each one is dropped: undoing it would change the page without the source.
        /// Never cleared, because it never holds anything, and an undo group WebKit opens on
        /// it still closes.
        private let webKitUndoSink: UndoManager = {
            let manager = UndoManager()
            manager.disableUndoRegistration()
            return manager
        }()

        private var routesUndo: Bool {
            undoRouting?.allowsTextEditing == true
        }

        private var routedUndoManager: UndoManager? {
            // A workspace can revoke the writer while its editor remains mounted.
            // Never fall back to a live binding when the workspace refuses the target.
            guard undoTarget != nil else { return undoRouting?.textEditUndoManager }
            return focusedUndoTarget?.undoManager
        }

        /// `WKWebView` takes its undo manager from the responder chain.
        override public var undoManager: UndoManager? {
            routesUndo ? webKitUndoSink : super.undoManager
        }

        /// The web view does not respond to `undo:`, so the action reaches this view before
        /// the window, whose own undo stack has none of the source's steps.
        override public func responds(to selector: Selector!) -> Bool {
            if selector == #selector(undo(_:)) || selector == #selector(redo(_:)) {
                // AppKit asks on the main thread; older SDKs do not say so. The routing
                // cannot be read anywhere else, so there the view takes no part.
                guard Thread.isMainThread else { return false }
                return MainActor.assumeIsolated { routesUndo }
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

        private var focusedUndoTarget: NSResponder? {
            guard let window, window.isKeyWindow,
                  let webView = hostedWebView, webView.superview === self,
                  let focus = window.firstResponder as? NSView,
                  focus === webView || focus.isDescendant(of: webView)
            else { return nil }
            return undoTarget?(window)
        }

        /// Leave validation, action titles and delivery to the same responder as in Source.
        override public func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
            if action == Selector(("undo:")) || action == Selector(("redo:")),
               let target = focusedUndoTarget, target.responds(to: action)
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

    extension PreviewWebHostView: NSUserInterfaceValidations {
        public func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
            let isUndo = item.action == #selector(undo(_:))
            // `NSView` validates nothing, so an action this view inherits stays enabled.
            guard isUndo || item.action == #selector(redo(_:)) else { return true }
            // With no editor's stack the empty sink titles the items plainly and disables them.
            let manager = routedUndoManager ?? webKitUndoSink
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
