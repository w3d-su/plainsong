import AppKit
import CoreGraphics
import QuartzCore

/// Frosted glass backdrop behind the transparent editor and preview (`NSVisualEffectView` + `GlassLayerTree`).
@MainActor
public final class GlassBackdropView: NSView {
    public struct Style: Equatable, Sendable {
        public var animates, isOpaque: Bool
        public init(animates: Bool = true, isOpaque: Bool = false) {
            self.animates = animates
            self.isOpaque = isOpaque
        }
    }

    /// The material under the glass. It follows the appearance, as every semantic material does.
    static let material = NSVisualEffectView.Material.hudWindow
    public var theme: GlassTheme {
        didSet { if theme != oldValue { syncAppearanceAndMotion(reapplyPalette: true) } }
    }

    public var style: Style {
        didSet { if style != oldValue { syncAppearanceAndMotion(reapplyPalette: false) } }
    }

    /// Keeps the light moving while the app is inactive or the window hidden. Typing
    /// performance tests time keystrokes over moving light in a test host that is never the
    /// active app, where the window's own notifications would otherwise hold it still.
    var keepsMovingForTesting = false {
        didSet { updateMotion() }
    }

    let blur = NSVisualEffectView(), tree: GlassLayerTree
    private let glassView = NSView()
    private weak var observedWindow: NSWindow?
    private var observers: [NotificationToken] = []

    public init(theme: GlassTheme, style: Style = Style()) {
        self.theme = theme
        self.style = style
        tree = GlassLayerTree(palette: .palette(for: theme, variant: .light))
        super.init(frame: .zero)
        wantsLayer = true
        blur.blendingMode = .behindWindow
        blur.material = Self.material
        blur.state = .active
        // Layer-hosting: AppKit leaves the tree alone and never asks the view to draw.
        glassView.layer = tree.root
        glassView.wantsLayer = true
        addSubview(blur)
        addSubview(glassView)
        syncAppearanceAndMotion(reapplyPalette: true)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The light is moving now: animated, and not held because the app or window is away.
    public var isMoving: Bool {
        tree.hasAnimations && !tree.isPaused
    }

    public var paletteVariant: GlassPalette.Variant {
        tree.palette.variant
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
        tree.apply(palette: .palette(for: theme, variant: GlassPalette.Variant(appearance: effectiveAppearance)))
    }

    override public func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow !== observedWindow {
            observers.removeAll()
            observedWindow = nil
        }
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window, window !== observedWindow {
            observers.removeAll()
            observedWindow = window
            let nc = NotificationCenter.default
            let specs: [(Notification.Name, AnyObject?)] = [
                (NSWindow.didChangeOcclusionStateNotification, window),
                (NSApplication.didBecomeActiveNotification, nil), (NSApplication.didResignActiveNotification, nil),
            ]
            observers = specs.map { name, obj in
                NotificationToken(nc.addObserver(forName: name, object: obj, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateMotion() }
                })
            }
        }
        layoutLayers()
        updateMotion()
    }

    private func layoutLayers() {
        blur.frame = bounds
        glassView.frame = bounds
        tree.layout(bounds: bounds, contentsScale: window?.backingScaleFactor ?? 2)
    }

    private func syncAppearanceAndMotion(reapplyPalette: Bool) {
        if reapplyPalette {
            tree.apply(palette: .palette(for: theme, variant: GlassPalette.Variant(appearance: effectiveAppearance)))
        }
        tree.setOpaque(style.isOpaque)
        // The solid veil covers it anyway; hidden, the window server skips the blur.
        blur.isHidden = style.isOpaque
        tree.setAnimated(style.animates && !style.isOpaque && tree.palette.glow != nil)
        updateMotion()
    }

    private func updateMotion() {
        guard tree.hasAnimations else { return }
        let vis = window.map { $0.occlusionState.contains(.visible) && !$0.isMiniaturized } ?? false
        let active = NSApp?.isActive ?? false
        tree.setPaused(!(keepsMovingForTesting || Self.shouldMove(appIsActive: active, windowIsVisible: vis)))
    }
}

/// Seeded film grain tile shared across all glass windows (`GlassContrastTests` reads it).
enum GlassGrain {
    static let tileSize = 192, peakAlpha = 0.9, seed: UInt64 = 0x5EED_F11A_6A1A, tile = makeTile()

    /// Premultiplied RGBA bytes of the tile.
    static func tileBytes(size: Int = tileSize, seed: UInt64 = seed) -> [UInt8] {
        var rng = SplitMix64(seed: seed), bytes = [UInt8](repeating: 0, count: size * size * 4)
        for px in 0 ..< size * size {
            let signed = ((rng.nextUnit() + rng.nextUnit() + rng.nextUnit()) / 3 - 0.5) * 2
            let alpha = UInt8((min(1, abs(signed) * 1.6) * peakAlpha * 255).rounded())
            let ch: UInt8 = signed > 0 ? alpha : 0, base = px * 4
            bytes[base] = ch
            bytes[base + 1] = ch
            bytes[base + 2] = ch
            bytes[base + 3] = alpha
        }
        return bytes
    }

    static func makeTile(size: Int = tileSize, seed: UInt64 = seed) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(tileBytes(size: size, seed: seed)) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        return CGImage(
            width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4, space: space,
            bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}

/// Small seedable PRNG (also used by `PerformanceTests` via `@testable import EditorKit`).
struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var val = (state ^ (state >> 30)) &* 0xBF58_476D_1CE4_E5B9
        val = (val ^ (val >> 27)) &* 0x94D0_49BB_1331_11EB
        return val ^ (val >> 31)
    }

    /// Uniform in 0..<1, from the top 53 bits.
    mutating func nextUnit() -> Double {
        Double(next() >> 11) / Double(UInt64(1) << 53)
    }
}

/// Core Animation layer tree above the system blur: limit, glow, veil, sheen, film grain.
@MainActor
final class GlassLayerTree {
    static let driftKey = "plainsong.glass.drift", breatheKey = "plainsong.glass.breathe"
    static let swellKey = "plainsong.glass.swell"
    private static let standardAnimations = GlassMotion.standard.lightAnimations()

    let root = CALayer(), limit = CALayer(), glow = CALayer(), veil = CALayer(), sheen = CAGradientLayer()
    let arcHalation = GlassLayerTree.makeRadialLayer(), arcSpectrum = GlassLayerTree.makeRadialLayer()
    let grainGrid = CAReplicatorLayer(), grainRow = CAReplicatorLayer(), grainTile = CALayer()
    private(set) var orbLayers: [CAGradientLayer] = [], palette: GlassPalette
    let motion: GlassMotion
    private(set) var isOpaque = false, hasAnimations = false, isPaused = false
    private var bounds = CGRect.zero

    init(palette: GlassPalette, motion: GlassMotion = .standard) {
        self.palette = palette
        self.motion = motion
        root.masksToBounds = true
        root.name = "glass"
        [limit, glow, veil, sheen, grainGrid].forEach(root.addSublayer)
        orbLayers = motion.orbs.map { _ in Self.makeRadialLayer() }
        (orbLayers + [arcHalation, arcSpectrum]).forEach(glow.addSublayer)
        // The sheen falls from the top-leading corner; the layer is not flipped, so y = 1 is the top.
        sheen.startPoint = CGPoint(x: 0, y: 1)
        sheen.endPoint = CGPoint(x: 0.55, y: 0.35)
        grainTile.contents = GlassGrain.tile
        grainTile.contentsScale = 1
        grainTile.magnificationFilter = .linear
        grainRow.addSublayer(grainTile)
        grainGrid.addSublayer(grainRow)
        withoutImplicitAnimations {
            applyColors()
            for (layer, orb) in zip(orbLayers, motion.orbs) {
                layer.anchorPoint = motion.anchor(orb.drift.first ?? .zero)
                layer.opacity = Float(orb.breathe.upperBound)
            }
            for layer in [arcHalation, arcSpectrum] {
                layer.anchorPoint = motion.anchor(motion.arc.drift.first ?? .zero)
                layer.opacity = Float(motion.arc.breathe.upperBound)
            }
        }
    }

    func apply(palette: GlassPalette) {
        if palette != self.palette {
            self.palette = palette
            withoutImplicitAnimations(applyColors)
        }
    }

    /// Reduce Transparency: the veil becomes solid and hides the glow and the grain.
    func setOpaque(_ isOpaque: Bool) {
        if isOpaque != self.isOpaque {
            self.isOpaque = isOpaque
            withoutImplicitAnimations(applyColors)
        }
    }

    func layout(bounds: CGRect, contentsScale: CGFloat) {
        guard bounds != self.bounds || root.contentsScale != contentsScale else { return }
        self.bounds = bounds
        withoutImplicitAnimations {
            root.contentsScale = contentsScale
            for layer in [limit, glow, veil, sheen, grainGrid] as [CALayer] {
                layer.frame = bounds
                layer.contentsScale = contentsScale
            }
            let glowScale = min(contentsScale, 1), longer = max(bounds.width, bounds.height)
            let place = { (layer: CALayer, size: CGFloat, center: CGPoint) in
                let pos = CGPoint(
                    x: bounds.minX + center.x * bounds.width,
                    y: bounds.minY + (1 - center.y) * bounds.height
                )
                layer.bounds = CGRect(x: 0, y: 0, width: size, height: size)
                layer.position = pos
                layer.contentsScale = glowScale
            }
            zip(orbLayers, motion.orbs).forEach { place($0, longer * $1.diameter, $1.center) }
            [arcHalation, arcSpectrum].forEach { place($0, longer * motion.arc.radius * 2, motion.arc.center) }
            // One tile pixel per point; the replicators repeat the tile across the backdrop.
            let tile = CGFloat(GlassGrain.tileSize)
            grainTile.frame = CGRect(x: 0, y: 0, width: tile, height: tile)
            grainRow.frame = CGRect(x: 0, y: 0, width: bounds.width, height: tile)
            grainRow.instanceCount = max(1, Int((bounds.width / tile).rounded(.up)))
            grainRow.instanceTransform = CATransform3DMakeTranslation(tile, 0, 0)
            grainGrid.instanceCount = max(1, Int((bounds.height / tile).rounded(.up)))
            grainGrid.instanceTransform = CATransform3DMakeTranslation(0, tile, 0)
        }
    }

    /// Adds the repeating animations, or removes them so the static frame shows.
    func setAnimated(_ animated: Bool) {
        guard animated != hasAnimations else { return }
        hasAnimations = animated
        let layers = orbLayers + [arcHalation, arcSpectrum]
        guard animated else {
            layers.forEach { layer in [Self.driftKey, Self.breatheKey, Self.swellKey].forEach(layer.removeAnimation) }
            setPaused(false)
            return
        }
        let anims = motion == .standard ? Self.standardAnimations : motion.lightAnimations()
        for (layer, light) in zip(layers, anims) {
            layer.add(light.drift, forKey: Self.driftKey)
            layer.add(light.breathe, forKey: Self.breatheKey)
            if let swell = light.swell { layer.add(swell, forKey: Self.swellKey) }
        }
    }

    /// Freezes the animations where they are, or lets them continue from that frame.
    func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        if paused {
            root.timeOffset = root.convertTime(CACurrentMediaTime(), from: nil)
            root.speed = 0
        } else {
            let pausedAt = root.timeOffset
            root.speed = 1
            root.timeOffset = 0
            root.beginTime = 0
            root.beginTime = root.convertTime(CACurrentMediaTime(), from: nil) - pausedAt
        }
    }

    private func applyColors() {
        if let light = palette.glow { applyGlowColors(light) }
        let gray = palette.blurLimit
        limit.backgroundColor = GlassRGBA(red: gray, green: gray, blue: gray).cgColor
        limit.compositingFilter = palette.variant == .light ? "lightenBlendMode" : "darkenBlendMode"
        // Under the solid veil nothing shows through to limit.
        limit.isHidden = isOpaque
        veil.backgroundColor = palette.veil.withAlpha(isOpaque ? 1 : palette.veil.alpha).cgColor
        sheen.colors = [palette.sheen.cgColor, palette.sheen.withAlpha(0).cgColor]
        glow.isHidden = isOpaque || palette.glow == nil
        grainGrid.opacity = isOpaque ? 0 : Float(palette.grainOpacity)
    }

    private func applyGlowColors(_ light: GlassPalette.Glow) {
        for (layer, orb) in zip(orbLayers, light.orbs) {
            let col = orb.color, fringe = light.orbHalation
            let core = GlassRGBA(red: 1, green: 1, blue: 1, alpha: light.orbCore).composited(over: col)
            let mid = col.withAlpha(col.alpha * 0.55), edge = fringe.composited(over: col.withAlpha(col.alpha * 0.18))
            layer.colors = [core, col, mid, edge, fringe.withAlpha(0)].map(\.cgColor)
            layer.locations = [0, 0.16, 0.42, 0.72, 1]
        }
        let hal = light.arcHalation, inner = motion.arc.halation.lowerBound, outer = motion.arc.halation.upperBound
        let mid = (inner + outer) / 2, half = hal.withAlpha(hal.alpha * 0.55), zero = hal.withAlpha(0)
        arcHalation.colors = [zero, zero, half, hal, half, zero].map(\.cgColor)
        arcHalation.locations = [0, inner, (inner + mid) / 2, mid, (mid + outer) / 2, outer].map { NSNumber(value: $0) }
        let band = motion.arc.spectrum, step = (band.upperBound - band.lowerBound) / Double(light.spectrum.count + 1)
        let clear = light.spectrum.first?.withAlpha(0) ?? GlassRGBA(red: 0, green: 0, blue: 0, alpha: 0)
        var colors = [clear.cgColor, clear.cgColor], locs = [0, band.lowerBound]
        for (idx, col) in light.spectrum.enumerated() {
            let edge = idx == 0 || idx == light.spectrum.count - 1
            colors.append(col.withAlpha(col.alpha * (edge ? 0.5 : 1)).cgColor)
            locs.append(band.lowerBound + step * Double(idx + 1))
        }
        colors.append((light.spectrum.last ?? clear).withAlpha(0).cgColor)
        locs.append(band.upperBound)
        arcSpectrum.colors = colors
        arcSpectrum.locations = locs.map { NSNumber(value: $0) }
    }

    private func withoutImplicitAnimations(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    private static func makeRadialLayer() -> CAGradientLayer {
        let layer = CAGradientLayer()
        layer.type = .radial
        layer.startPoint = CGPoint(x: 0.5, y: 0.5)
        layer.endPoint = CGPoint(x: 1, y: 1)
        return layer
    }
}
