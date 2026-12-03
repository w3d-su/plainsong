import AppKit

/// The decorative backdrop of the Prism Glass editor theme: slowly moving prismatic light
/// under frosted glass with film grain. The App places it behind the editor and the
/// preview, which both draw with transparent backgrounds over it.
///
/// It hosts `PrismGlassLayerTree`, whose animations run in the window server. The view
/// takes no clicks, is not an accessibility element, and moves only while its app is
/// active and its window is visible; otherwise it holds the current frame.
@MainActor
public final class PrismGlassBackdropView: NSView {
    public struct Style: Equatable, Sendable {
        /// The lights move. Off under Reduce Motion.
        public var animates: Bool
        /// Solid glass with no light or grain behind the text, for Reduce Transparency.
        public var isOpaque: Bool

        public init(animates: Bool = true, isOpaque: Bool = false) {
            self.animates = animates
            self.isOpaque = isOpaque
        }
    }

    public var style: Style {
        didSet {
            guard style != oldValue else { return }
            applyStyle()
        }
    }

    let tree: PrismGlassLayerTree
    private weak var observedWindow: NSWindow?

    public init(style: Style = Style()) {
        self.style = style
        tree = PrismGlassLayerTree(palette: .light)
        super.init(frame: .zero)
        // Layer-hosting: AppKit leaves the tree alone and never asks this view to draw.
        layer = tree.root
        wantsLayer = true
        applyAppearance()
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The lights are moving now: animated, and not held because the app or window is away.
    public var isMoving: Bool {
        tree.hasAnimations && !tree.isPaused
    }

    public var paletteVariant: PrismGlassPalette.Variant {
        tree.palette.variant
    }

    /// Keeps the lights moving while the app is inactive or the window hidden. Typing
    /// performance tests time keystrokes over moving light in a test host that is never the
    /// active app, where the window's own notifications would otherwise hold it still.
    var keepsMovingForTesting = false {
        didSet { updateMotion() }
    }

    /// Whether the lights should move: only while someone is likely to be looking.
    public nonisolated static func shouldMove(appIsActive: Bool, windowIsVisible: Bool) -> Bool {
        appIsActive && windowIsVisible
    }

    override public func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    override public func isAccessibilityElement() -> Bool {
        false
    }

    override public func layout() {
        super.layout()
        layoutTree()
    }

    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutTree()
    }

    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layoutTree()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    override public func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        guard newWindow !== observedWindow else { return }
        stopObservingWindow()
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeWindow()
        layoutTree()
        updateMotion()
    }

    private func layoutTree() {
        tree.layout(bounds: bounds, contentsScale: window?.backingScaleFactor ?? 2)
    }

    private func applyAppearance() {
        tree.apply(palette: .palette(for: PrismGlassPalette.Variant(appearance: effectiveAppearance)))
    }

    private func applyStyle() {
        tree.setOpaque(style.isOpaque)
        tree.setAnimated(style.animates && !style.isOpaque)
        updateMotion()
    }

    private func updateMotion() {
        guard tree.hasAnimations else { return }
        let windowIsVisible = window.map { $0.occlusionState.contains(.visible) && !$0.isMiniaturized } ?? false
        let appIsActive = NSApp?.isActive ?? false
        let moves = keepsMovingForTesting || Self.shouldMove(appIsActive: appIsActive, windowIsVisible: windowIsVisible)
        tree.setPaused(!moves)
    }

    private func observeWindow() {
        guard let window, window !== observedWindow else { return }
        stopObservingWindow()
        observedWindow = window
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(motionConditionsChanged(_:)),
            name: NSWindow.didChangeOcclusionStateNotification,
            object: window
        )
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            center.addObserver(self, selector: #selector(motionConditionsChanged(_:)), name: name, object: nil)
        }
    }

    private func stopObservingWindow() {
        let center = NotificationCenter.default
        if let observedWindow {
            center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: observedWindow)
        }
        center.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: nil)
        center.removeObserver(self, name: NSApplication.didResignActiveNotification, object: nil)
        observedWindow = nil
    }

    @objc private func motionConditionsChanged(_: Notification) {
        updateMotion()
    }
}
