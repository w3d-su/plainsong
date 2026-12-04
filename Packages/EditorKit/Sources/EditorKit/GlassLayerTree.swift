import Foundation
import QuartzCore

/// The glass backdrop's Core Animation layers above the system material, bottom to top:
/// the blur limit, the glow (light orbs and the spectral arc with its halation), the frosted
/// veil, the sheen, and the film grain.
///
/// The blur limit is a gray composited with a darken (dark glass) or lighten (light glass)
/// blend, the way the system material bounds its own tone layer, so the window server clips
/// whatever shows through from behind the window to `GlassPalette.blurLimit`.
///
/// Every animation is a repeating `CAAnimation` committed once, so the window server
/// interpolates it: the app's main thread does no work per frame, and typing never waits
/// on the backdrop. Pausing sets the root layer's speed to zero, which freezes every
/// animation below it in place; resuming continues from that frame.
@MainActor
final class GlassLayerTree {
    static let driftKey = "plainsong.glass.drift"
    static let breatheKey = "plainsong.glass.breathe"
    static let swellKey = "plainsong.glass.swell"

    let root = CALayer()
    let limit = CALayer()
    let glow = CALayer()
    let arcHalation = CAGradientLayer()
    let arcSpectrum = CAGradientLayer()
    private(set) var orbLayers: [CAGradientLayer] = []
    let veil = CALayer()
    let sheen = CAGradientLayer()
    let grainGrid = CAReplicatorLayer()
    let grainRow = CAReplicatorLayer()
    let grainTile = CALayer()

    private(set) var palette: GlassPalette
    let motion: GlassMotion
    private(set) var isOpaque = false
    private(set) var hasAnimations = false
    private(set) var isPaused = false
    private var bounds = CGRect.zero

    init(palette: GlassPalette, motion: GlassMotion = .standard) {
        self.palette = palette
        self.motion = motion
        root.masksToBounds = true
        root.name = "glass"
        for layer in [limit, glow, veil, sheen, grainGrid] as [CALayer] {
            root.addSublayer(layer)
        }
        orbLayers = motion.orbs.map { _ in
            let orb = CAGradientLayer()
            orb.type = .radial
            orb.startPoint = CGPoint(x: 0.5, y: 0.5)
            orb.endPoint = CGPoint(x: 1, y: 1)
            return orb
        }
        orbLayers.forEach(glow.addSublayer)
        for ring in [arcHalation, arcSpectrum] {
            ring.type = .radial
            ring.startPoint = CGPoint(x: 0.5, y: 0.5)
            ring.endPoint = CGPoint(x: 1, y: 1)
            glow.addSublayer(ring)
        }
        // The sheen falls from the top-leading corner; the layer is not flipped, so y = 1 is the top.
        sheen.startPoint = CGPoint(x: 0, y: 1)
        sheen.endPoint = CGPoint(x: 0.55, y: 0.35)

        grainTile.contents = GlassGrain.makeTile()
        grainTile.contentsScale = 1
        grainTile.magnificationFilter = .linear
        grainRow.addSublayer(grainTile)
        grainGrid.addSublayer(grainRow)

        withoutImplicitAnimations {
            applyColors()
            placeStaticFrame()
        }
    }

    // MARK: - Appearance

    func apply(palette: GlassPalette) {
        guard palette != self.palette else { return }
        self.palette = palette
        withoutImplicitAnimations(applyColors)
    }

    /// Reduce Transparency: the veil becomes solid and hides the glow and the grain.
    func setOpaque(_ isOpaque: Bool) {
        guard isOpaque != self.isOpaque else { return }
        self.isOpaque = isOpaque
        withoutImplicitAnimations(applyColors)
    }

    private func applyColors() {
        if let light = palette.glow {
            applyGlowColors(light)
        }
        let limitGray = palette.blurLimit
        limit.backgroundColor = GlassRGBA(red: limitGray, green: limitGray, blue: limitGray).cgColor
        limit.compositingFilter = Self.limitBlendMode(for: palette.variant)
        // Under the solid veil nothing shows through to limit.
        limit.isHidden = isOpaque
        veil.backgroundColor = palette.veil.withAlpha(isOpaque ? 1 : palette.veil.alpha).cgColor
        sheen.colors = [palette.sheen.cgColor, palette.sheen.withAlpha(0).cgColor]
        glow.isHidden = isOpaque || palette.glow == nil
        grainGrid.opacity = isOpaque ? 0 : Float(palette.grainOpacity)
    }

    private func applyGlowColors(_ light: GlassPalette.Glow) {
        for (layer, orb) in zip(orbLayers, light.orbs) {
            let color = orb.color
            let fringe = light.orbHalation
            // A brighter core blooms into the hue, which fades through the halation fringe.
            let core = GlassRGBA(red: 1, green: 1, blue: 1, alpha: light.orbCore).composited(over: color)
            layer.colors = [
                core.cgColor,
                color.cgColor,
                color.withAlpha(color.alpha * 0.55).cgColor,
                fringe.composited(over: color.withAlpha(color.alpha * 0.18)).cgColor,
                fringe.withAlpha(0).cgColor,
            ]
            layer.locations = [0, 0.16, 0.42, 0.72, 1]
        }
        applyRingColors(light)
    }

    private func applyRingColors(_ light: GlassPalette.Glow) {
        let halation: GlassRGBA = light.arcHalation
        let inner: Double = motion.arc.halation.lowerBound
        let outer: Double = motion.arc.halation.upperBound
        let middle: Double = (inner + outer) / 2
        let halfway: GlassRGBA = halation.withAlpha(halation.alpha * 0.55)
        let haloColors: [GlassRGBA] = [
            halation.withAlpha(0), halation.withAlpha(0), halfway, halation, halfway, halation.withAlpha(0),
        ]
        let haloLocations: [Double] = [0, inner, (inner + middle) / 2, middle, (middle + outer) / 2, outer]
        arcHalation.colors = haloColors.map(\.cgColor)
        arcHalation.locations = haloLocations.map { NSNumber(value: $0) }

        let band = motion.arc.spectrum
        let step = (band.upperBound - band.lowerBound) / Double(light.spectrum.count + 1)
        let clear = light.spectrum.first?.withAlpha(0) ?? GlassRGBA(red: 0, green: 0, blue: 0, alpha: 0)
        var colors = [clear.cgColor, clear.cgColor]
        var locations = [0, band.lowerBound]
        for (index, color) in light.spectrum.enumerated() {
            // Feather the outermost bands so the arc has no edge.
            let isEdge = index == 0 || index == light.spectrum.count - 1
            colors.append(color.withAlpha(color.alpha * (isEdge ? 0.5 : 1)).cgColor)
            locations.append(band.lowerBound + step * Double(index + 1))
        }
        colors.append((light.spectrum.last ?? clear).withAlpha(0).cgColor)
        locations.append(band.upperBound)
        arcSpectrum.colors = colors
        arcSpectrum.locations = locations.map { NSNumber(value: $0) }
    }

    // MARK: - Geometry

    func layout(bounds: CGRect, contentsScale: CGFloat) {
        guard bounds != self.bounds || root.contentsScale != contentsScale else { return }
        self.bounds = bounds
        withoutImplicitAnimations {
            root.contentsScale = contentsScale
            for layer in [limit, glow, veil, sheen, grainGrid] as [CALayer] {
                layer.frame = bounds
                layer.contentsScale = contentsScale
            }
            let longer = max(bounds.width, bounds.height)
            for (layer, orb) in zip(orbLayers, motion.orbs) {
                let diameter = longer * orb.diameter
                layer.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
                layer.position = point(orb.center, in: bounds)
                layer.contentsScale = contentsScale
            }
            let ring = longer * motion.arc.radius * 2
            for layer in [arcHalation, arcSpectrum] {
                layer.bounds = CGRect(x: 0, y: 0, width: ring, height: ring)
                layer.position = point(motion.arc.center, in: bounds)
                layer.contentsScale = contentsScale
            }
            layoutGrain(in: bounds)
        }
    }

    private func layoutGrain(in bounds: CGRect) {
        // One tile pixel per point; the replicators repeat the tile across the backdrop.
        let tile = CGFloat(GlassGrain.tileSize)
        grainTile.frame = CGRect(x: 0, y: 0, width: tile, height: tile)
        grainRow.frame = CGRect(x: 0, y: 0, width: bounds.width, height: tile)
        grainRow.instanceCount = max(1, Int((bounds.width / tile).rounded(.up)))
        grainRow.instanceTransform = CATransform3DMakeTranslation(tile, 0, 0)
        grainGrid.instanceCount = max(1, Int((bounds.height / tile).rounded(.up)))
        grainGrid.instanceTransform = CATransform3DMakeTranslation(0, tile, 0)
    }

    /// Unit coordinates with the origin top-leading, to the root layer's unflipped space.
    private func point(_ unit: CGPoint, in bounds: CGRect) -> CGPoint {
        CGPoint(x: bounds.minX + unit.x * bounds.width, y: bounds.minY + (1 - unit.y) * bounds.height)
    }

    /// The composition shown without motion: every layer at its first keyframe.
    private func placeStaticFrame() {
        for (layer, orb) in zip(orbLayers, motion.orbs) {
            layer.anchorPoint = anchor(orb.drift.first ?? .zero)
            layer.opacity = Float(orb.breathe.upperBound)
        }
        for layer in [arcHalation, arcSpectrum] {
            layer.anchorPoint = anchor(motion.arc.drift.first ?? .zero)
            layer.opacity = Float(motion.arc.breathe.upperBound)
        }
    }

    /// A drift offset (top-leading, y down) as an anchor point in the unflipped layer.
    func anchor(_ offset: CGVector) -> CGPoint {
        CGPoint(x: 0.5 + offset.dx, y: 0.5 - offset.dy)
    }

    // MARK: - Motion

    /// Adds the repeating animations, or removes them so the static frame shows.
    func setAnimated(_ animated: Bool) {
        guard animated != hasAnimations else { return }
        hasAnimations = animated
        let animatedLayers = orbLayers + [arcHalation, arcSpectrum]
        guard animated else {
            for layer in animatedLayers {
                layer.removeAnimation(forKey: Self.driftKey)
                layer.removeAnimation(forKey: Self.breatheKey)
                layer.removeAnimation(forKey: Self.swellKey)
            }
            return
        }
        for (layer, orb) in zip(orbLayers, motion.orbs) {
            layer.add(drift(orb.drift, duration: orb.driftDuration), forKey: Self.driftKey)
            layer.add(breathe(orb.breathe, duration: orb.breatheDuration), forKey: Self.breatheKey)
        }
        let arc = motion.arc
        for layer in [arcHalation, arcSpectrum] {
            layer.add(drift(arc.drift, duration: arc.driftDuration), forKey: Self.driftKey)
            layer.add(breathe(arc.breathe, duration: arc.breatheDuration), forKey: Self.breatheKey)
            layer.add(swell(arc.swell, duration: arc.swellDuration), forKey: Self.swellKey)
        }
    }

    /// Freezes the animations where they are, or lets them continue from that frame.
    func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        if paused {
            let now = root.convertTime(CACurrentMediaTime(), from: nil)
            root.speed = 0
            root.timeOffset = now
        } else {
            let pausedAt = root.timeOffset
            root.speed = 1
            root.timeOffset = 0
            root.beginTime = 0
            root.beginTime = root.convertTime(CACurrentMediaTime(), from: nil) - pausedAt
        }
    }

    private func drift(_ offsets: [CGVector], duration: Double) -> CAAnimation {
        let animation = CAKeyframeAnimation(keyPath: "anchorPoint")
        animation.values = offsets.map { NSValue(point: anchor($0)) }
        animation.calculationMode = .cubic
        return repeating(animation, duration: duration)
    }

    private func breathe(_ range: ClosedRange<Double>, duration: Double) -> CAAnimation {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = range.upperBound
        animation.toValue = range.lowerBound
        return repeating(animation, duration: duration)
    }

    private func swell(_ range: ClosedRange<Double>, duration: Double) -> CAAnimation {
        let animation = CABasicAnimation(keyPath: "transform.scale")
        animation.fromValue = range.lowerBound
        animation.toValue = range.upperBound
        return repeating(animation, duration: duration)
    }

    private func repeating(_ animation: CAPropertyAnimation, duration: Double) -> CAAnimation {
        animation.duration = duration
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        animation.isRemovedOnCompletion = false
        animation.preferredFrameRateRange = CAFrameRateRange(
            minimum: motion.minimumFrameRate,
            maximum: motion.maximumFrameRate,
            preferred: motion.preferredFrameRate
        )
        return animation
    }

    private func withoutImplicitAnimations(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }
}

extension GlassLayerTree {
    /// The window server's blend mode that keeps the lighter (light glass) or darker (dark
    /// glass) of the limit and what lies beneath it; the system material bounds its own tone
    /// layer with the same two.
    static func limitBlendMode(for variant: GlassPalette.Variant) -> String {
        switch variant {
        case .light: "lightenBlendMode"
        case .dark: "darkenBlendMode"
        }
    }
}
