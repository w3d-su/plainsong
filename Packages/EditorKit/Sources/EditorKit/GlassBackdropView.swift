import AppKit

/// The backdrop of the glass editor themes: the system material blurring whatever is behind
/// the window, under frosted glass with a sheen and film grain, and for Glacier and Dusk
/// slowly moving colored light between the two. The App places it behind the editor and the
/// preview, which both draw with transparent backgrounds over it.
///
/// The blur is an `NSVisualEffectView` the window server composites from what lies behind
/// the window; the light, veil, sheen and grain are `GlassLayerTree`, whose animations the
/// window server runs as well. The view takes no clicks, is not an accessibility element,
/// and its light moves only while its app is active and its window is visible; otherwise it
/// holds the current frame.
@MainActor
public final class GlassBackdropView: NSView {
    public struct Style: Equatable, Sendable {
        /// The light moves. Off under Reduce Motion.
        public var animates: Bool
        /// Solid glass with no blur, light or grain behind the text, for Reduce Transparency.
        public var isOpaque: Bool

        public init(animates: Bool = true, isOpaque: Bool = false) {
            self.animates = animates
            self.isOpaque = isOpaque
        }
    }

    /// The material under the glass. It follows the appearance, as every semantic material does.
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
        // Blur while the window is inactive too, so the glass does not turn gray behind another app.
        blur.state = .active
        // Layer-hosting: AppKit leaves the tree alone and never asks the view to draw.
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

    /// The light is moving now: animated, and not held because the app or window is away.
    public var isMoving: Bool {
        tree.hasAnimations && !tree.isPaused
    }

    public var paletteVariant: GlassPalette.Variant {
        tree.palette.variant
    }

    /// Keeps the light moving while the app is inactive or the window hidden. Typing
    /// performance tests time keystrokes over moving light in a test host that is never the
    /// active app, where the window's own notifications would otherwise hold it still.
    var keepsMovingForTesting = false {
        didSet { updateMotion() }
    }

    /// Whether the light should move: only while someone is likely to be looking.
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
        super.layout()
        layoutLayers()
    }

    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutLayers()
    }

    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layoutLayers()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyPalette()
    }

    override public func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        guard newWindow !== observedWindow else { return }
        stopObservingWindow()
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
        // The solid veil covers it anyway; hidden, the window server skips the blur.
        blur.isHidden = style.isOpaque
        updateAnimation()
    }

    /// Only a theme with light has anything to move.
    private func updateAnimation() {
        tree.setAnimated(style.animates && !style.isOpaque && tree.palette.glow != nil)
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
