import AppKit

/// Frosted glass backdrop behind the transparent editor and preview (`NSVisualEffectView` + `GlassLayerTree`).
@MainActor
public final class GlassBackdropView: NSView {
    public struct Style: Equatable, Sendable {
        public var animates: Bool
        public var isOpaque: Bool

        public init(animates: Bool = true, isOpaque: Bool = false) {
            self.animates = animates
            self.isOpaque = isOpaque
        }
    }

    static let material = NSVisualEffectView.Material.hudWindow

    public var theme: GlassTheme {
        didSet {
            guard theme != oldValue else { return }
            applyPalette()
            updateAnimation()
        }
    }

    public var style: Style {
        didSet {
            guard style != oldValue else { return }
            applyStyle()
        }
    }

    let blur = NSVisualEffectView()
    let tree: GlassLayerTree
    private let glassView = NSView()
    private weak var observedWindow: NSWindow?

    public init(theme: GlassTheme, style: Style = Style()) {
        self.theme = theme
        self.style = style
        tree = GlassLayerTree(palette: .palette(for: theme, variant: .light))
        super.init(frame: .zero)
        wantsLayer = true
        blur.blendingMode = .behindWindow
        blur.material = Self.material
        blur.state = .active
        glassView.layer = tree.root
        glassView.wantsLayer = true
        addSubview(blur)
        addSubview(glassView)
        applyPalette()
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public var isMoving: Bool {
        tree.hasAnimations && !tree.isPaused
    }

    public var paletteVariant: GlassPalette.Variant {
        tree.palette.variant
    }

    var keepsMovingForTesting = false {
        didSet { updateMotion() }
    }

    public nonisolated static func shouldMove(appIsActive: Bool, windowIsVisible: Bool) -> Bool {
        appIsActive && windowIsVisible
    }

    override public func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    override public func isAccessibilityElement() -> Bool {
        false
    }

    override public func accessibilityChildren() -> [Any]? {
        []
    }

    override public func layout() {
        super.layout(); layoutLayers()
    }

    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize); layoutLayers()
    }

    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties(); layoutLayers()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance(); applyPalette()
    }

    override public func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow !== observedWindow { stopObservingWindow() }
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeWindow()
        layoutLayers()
        updateMotion()
    }

    private func layoutLayers() {
        blur.frame = bounds
        glassView.frame = bounds
        tree.layout(bounds: bounds, contentsScale: window?.backingScaleFactor ?? 2)
    }

    private func applyPalette() {
        tree.apply(palette: .palette(for: theme, variant: GlassPalette.Variant(appearance: effectiveAppearance)))
    }

    private func applyStyle() {
        tree.setOpaque(style.isOpaque)
        blur.isHidden = style.isOpaque
        updateAnimation()
    }

    private func updateAnimation() {
        tree.setAnimated(style.animates && !style.isOpaque && tree.palette.glow != nil)
        updateMotion()
    }

    private func updateMotion() {
        guard tree.hasAnimations else { return }
        let visible = window.map { $0.occlusionState.contains(.visible) && !$0.isMiniaturized } ?? false
        let moves = keepsMovingForTesting || Self.shouldMove(
            appIsActive: NSApp?.isActive ?? false,
            windowIsVisible: visible
        )
        tree.setPaused(!moves)
    }

    private func observeWindow() {
        guard let window, window !== observedWindow else { return }
        stopObservingWindow()
        observedWindow = window
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(motionConditionsChanged(_:)),
            name: NSWindow.didChangeOcclusionStateNotification, object: window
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
