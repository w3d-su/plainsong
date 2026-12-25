import CoreGraphics
import Foundation
import QuartzCore

/// Seeded film grain tile shared across all glass windows (`GlassContrastTests` reads it).
enum GlassGrain {
    static let tileSize = 192
    static let peakAlpha = 0.9
    static let seed: UInt64 = 0x5EED_F11A_6A1A
    static let tile = makeTile()

    static func tileBytes(size: Int = tileSize, seed: UInt64 = seed) -> [UInt8] {
        var rng = SplitMix64(seed: seed)
        var bytes = [UInt8](repeating: 0, count: size * size * 4)
        for pixel in 0 ..< size * size {
            let signed = ((rng.nextUnit() + rng.nextUnit() + rng.nextUnit()) / 3 - 0.5) * 2
            let alphaByte = UInt8((min(1, abs(signed) * 1.6) * peakAlpha * 255).rounded())
            let channel: UInt8 = signed > 0 ? alphaByte : 0
            let base = pixel * 4
            bytes[base] = channel; bytes[base + 1] = channel
            bytes[base + 2] = channel; bytes[base + 3] = alphaByte
        }
        return bytes
    }

    static func makeTile(size: Int = tileSize, seed: UInt64 = seed) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(tileBytes(size: size, seed: seed)) as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        return CGImage(
            width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: size * 4, space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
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
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    mutating func nextUnit() -> Double {
        Double(next() >> 11) / Double(UInt64(1) << 53)
    }
}

/// Core Animation layer tree above the system blur: limit, glow, veil, sheen, film grain.
@MainActor
final class GlassLayerTree {
    static let driftKey = "plainsong.glass.drift"
    static let breatheKey = "plainsong.glass.breathe"
    static let swellKey = "plainsong.glass.swell"
    private static let standardAnimations = GlassMotion.standard.lightAnimations()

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
        [limit, glow, veil, sheen, grainGrid].forEach(root.addSublayer)
        orbLayers = motion.orbs.map { _ in Self.makeRadialLayer() }
        orbLayers.forEach(glow.addSublayer)
        for ring in [arcHalation, arcSpectrum] {
            ring.type = .radial
            ring.startPoint = CGPoint(x: 0.5, y: 0.5)
            ring.endPoint = CGPoint(x: 1, y: 1)
            glow.addSublayer(ring)
        }
        sheen.startPoint = CGPoint(x: 0, y: 1)
        sheen.endPoint = CGPoint(x: 0.55, y: 0.35)
        grainTile.contents = GlassGrain.tile
        grainTile.contentsScale = 1
        grainTile.magnificationFilter = .linear
        grainRow.addSublayer(grainTile)
        grainGrid.addSublayer(grainRow)
        withoutImplicitAnimations { applyColors(); placeStaticFrame() }
    }

    func apply(palette: GlassPalette) {
        guard palette != self.palette else { return }
        self.palette = palette
        withoutImplicitAnimations(applyColors)
    }

    func setOpaque(_ isOpaque: Bool) {
        guard isOpaque != self.isOpaque else { return }
        self.isOpaque = isOpaque
        withoutImplicitAnimations(applyColors)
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
            // Soft radial glow layers sit under frosted veil + grain; 1x scale cuts Retina GPU fill 4x.
            let glowScale = min(contentsScale, 1)
            let longer = max(bounds.width, bounds.height)
            for (layer, orb) in zip(orbLayers, motion.orbs) {
                let diameter = longer * orb.diameter
                layer.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
                layer.position = point(orb.center, in: bounds)
                layer.contentsScale = glowScale
            }
            let ring = longer * motion.arc.radius * 2
            for layer in [arcHalation, arcSpectrum] {
                layer.bounds = CGRect(x: 0, y: 0, width: ring, height: ring)
                layer.position = point(motion.arc.center, in: bounds)
                layer.contentsScale = glowScale
            }
            let tile = CGFloat(GlassGrain.tileSize)
            grainTile.frame = CGRect(x: 0, y: 0, width: tile, height: tile)
            grainRow.frame = CGRect(x: 0, y: 0, width: bounds.width, height: tile)
            grainRow.instanceCount = max(1, Int((bounds.width / tile).rounded(.up)))
            grainRow.instanceTransform = CATransform3DMakeTranslation(tile, 0, 0)
            grainGrid.instanceCount = max(1, Int((bounds.height / tile).rounded(.up)))
            grainGrid.instanceTransform = CATransform3DMakeTranslation(0, tile, 0)
        }
    }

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
            // Clear any frozen speed=0 so non-animated states never stay paused.
            setPaused(false)
            return
        }
        let animations = motion == .standard ? Self.standardAnimations : motion.lightAnimations()
        for (layer, light) in zip(animatedLayers, animations) {
            layer.add(light.drift, forKey: Self.driftKey)
            layer.add(light.breathe, forKey: Self.breatheKey)
            if let swell = light.swell { layer.add(swell, forKey: Self.swellKey) }
        }
    }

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

    static func limitBlendMode(for variant: GlassPalette.Variant) -> String {
        variant == .light ? "lightenBlendMode" : "darkenBlendMode"
    }

    private func applyColors() {
        if let light = palette.glow { applyGlowColors(light) }
        let gray = palette.blurLimit
        limit.backgroundColor = GlassRGBA(red: gray, green: gray, blue: gray).cgColor
        limit.compositingFilter = Self.limitBlendMode(for: palette.variant)
        limit.isHidden = isOpaque
        veil.backgroundColor = palette.veil.withAlpha(isOpaque ? 1 : palette.veil.alpha).cgColor
        sheen.colors = [palette.sheen.cgColor, palette.sheen.withAlpha(0).cgColor]
        glow.isHidden = isOpaque || palette.glow == nil
        grainGrid.opacity = isOpaque ? 0 : Float(palette.grainOpacity)
    }

    private func applyGlowColors(_ light: GlassPalette.Glow) {
        for (layer, orb) in zip(orbLayers, light.orbs) {
            let color = orb.color, fringe = light.orbHalation
            let core = GlassRGBA(red: 1, green: 1, blue: 1, alpha: light.orbCore).composited(over: color)
            layer.colors = [
                core.cgColor, color.cgColor, color.withAlpha(color.alpha * 0.55).cgColor,
                fringe.composited(over: color.withAlpha(color.alpha * 0.18)).cgColor, fringe.withAlpha(0).cgColor,
            ]
            layer.locations = [0, 0.16, 0.42, 0.72, 1]
        }
        let hal = light.arcHalation
        let inner = motion.arc.halation.lowerBound, outer = motion.arc.halation.upperBound
        let mid = (inner + outer) / 2, half = hal.withAlpha(hal.alpha * 0.55)
        arcHalation.colors = [hal.withAlpha(0), hal.withAlpha(0), half, hal, half, hal.withAlpha(0)].map(\.cgColor)
        arcHalation.locations = [0, inner, (inner + mid) / 2, mid, (mid + outer) / 2, outer].map { NSNumber(value: $0) }

        let band = motion.arc.spectrum
        let step = (band.upperBound - band.lowerBound) / Double(light.spectrum.count + 1)
        let clear = light.spectrum.first?.withAlpha(0) ?? GlassRGBA(red: 0, green: 0, blue: 0, alpha: 0)
        var colors = [clear.cgColor, clear.cgColor]
        var locs = [0, band.lowerBound]
        for (idx, color) in light.spectrum.enumerated() {
            let edge = idx == 0 || idx == light.spectrum.count - 1
            colors.append(color.withAlpha(color.alpha * (edge ? 0.5 : 1)).cgColor)
            locs.append(band.lowerBound + step * Double(idx + 1))
        }
        colors.append((light.spectrum.last ?? clear).withAlpha(0).cgColor)
        locs.append(band.upperBound)
        arcSpectrum.colors = colors
        arcSpectrum.locations = locs.map { NSNumber(value: $0) }
    }

    private func placeStaticFrame() {
        for (layer, orb) in zip(orbLayers, motion.orbs) {
            layer.anchorPoint = motion.anchor(orb.drift.first ?? .zero)
            layer.opacity = Float(orb.breathe.upperBound)
        }
        for layer in [arcHalation, arcSpectrum] {
            layer.anchorPoint = motion.anchor(motion.arc.drift.first ?? .zero)
            layer.opacity = Float(motion.arc.breathe.upperBound)
        }
    }

    private func point(_ unit: CGPoint, in bounds: CGRect) -> CGPoint {
        CGPoint(x: bounds.minX + unit.x * bounds.width, y: bounds.minY + (1 - unit.y) * bounds.height)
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
