import AppKit
import QuartzCore

/// The ASCII Glass artwork: a mood tint, drifting aurora light, a field of ASCII glyphs
/// with ripples running through it, faint scanlines, a slow scan beam, and a glass sheen.
///
/// Every animation is a Core Animation animation, so the render server plays it and the
/// main thread does no per-frame work (agent.md §12). The glyph ripples come from one
/// glyph cell replicated over the grid: each copy runs the same keyframes a little later
/// than its neighbour, which turns one cell's animation into a wave across the field.
@MainActor
final class ASCIIGlassArtwork {
    /// Darkest to densest. The field rests on the dots and ripples climb the ramp.
    static let glyphRamp = ["·", ":", "-", "=", "+", "*", "#", "%", "@"]
    static let cellSize = CGSize(width: 14, height: 20)
    static let glyphFontSize: CGFloat = 11
    /// Seconds for one ripple to pass a cell, and the delay between neighbouring cells.
    static let ripplePeriod: CFTimeInterval = 4.8
    static let brightnessPeriod: CFTimeInterval = 7.7
    static let columnDelay: CFTimeInterval = 0.09
    static let rowDelay: CFTimeInterval = 0.16
    /// Unit space the aurora and cloud layers are laid out in, scaled to the bounds.
    static let unitSpace: CGFloat = 1000

    let root = CALayer()
    private let tint = CAGradientLayer()
    private let aurora = CALayer()
    private var auroraBlobs: [CAGradientLayer] = []
    private let field = CALayer()
    private let rows = CAReplicatorLayer()
    private let columns = CAReplicatorLayer()
    private let cell = CALayer()
    private let cloudMask = CALayer()
    private let cloudBase = CALayer()
    private let clouds = CALayer()
    private var cloudBlobs: [CAGradientLayer] = []
    private let scanlines = CAReplicatorLayer()
    private let scanline = CALayer()
    private let beam = CAGradientLayer()
    private let sheen = CAGradientLayer()

    private(set) var gridSize = (columns: 0, rows: 0)
    private var atlasScale: CGFloat = 0
    private var isDark = true
    private var beamStart: CFTimeInterval = 0

    init() {
        root.isGeometryFlipped = true
        root.masksToBounds = true
        tint.startPoint = CGPoint(x: 0, y: 0)
        tint.endPoint = CGPoint(x: 1, y: 1)
        root.addSublayer(tint)

        aurora.anchorPoint = .zero
        aurora.bounds = CGRect(x: 0, y: 0, width: Self.unitSpace, height: Self.unitSpace)
        auroraBlobs = (0 ..< 3).map { _ in Self.radialBlob() }
        auroraBlobs.forEach(aurora.addSublayer)
        root.addSublayer(aurora)

        cell.frame = CGRect(origin: .zero, size: Self.cellSize)
        cell.contentsGravity = .resize
        columns.instanceTransform = CATransform3DMakeTranslation(Self.cellSize.width, 0, 0)
        columns.instanceDelay = Self.columnDelay
        columns.addSublayer(cell)
        rows.instanceTransform = CATransform3DMakeTranslation(0, Self.cellSize.height, 0)
        rows.instanceDelay = Self.rowDelay
        rows.addSublayer(columns)
        field.addSublayer(rows)

        cloudBase.backgroundColor = NSColor.white.withAlphaComponent(0.3).cgColor
        cloudMask.addSublayer(cloudBase)
        clouds.anchorPoint = .zero
        clouds.bounds = CGRect(x: 0, y: 0, width: Self.unitSpace, height: Self.unitSpace)
        cloudBlobs = (0 ..< 3).map { _ in Self.radialBlob() }
        cloudBlobs.forEach(clouds.addSublayer)
        cloudMask.addSublayer(clouds)
        field.mask = cloudMask
        root.addSublayer(field)

        scanline.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        scanlines.instanceTransform = CATransform3DMakeTranslation(0, 3, 0)
        scanlines.addSublayer(scanline)
        root.addSublayer(scanlines)

        beam.startPoint = CGPoint(x: 0.5, y: 0)
        beam.endPoint = CGPoint(x: 0.5, y: 1)
        root.addSublayer(beam)

        sheen.startPoint = CGPoint(x: 0, y: 0)
        sheen.endPoint = CGPoint(x: 1, y: 1)
        sheen.locations = [0, 0.38, 0.5, 0.62, 1]
        root.addSublayer(sheen)

        layOutAuroraBlobs()
        layOutCloudBlobs()
        installAnimations()
    }

    // MARK: - Layout and appearance

    func layout(bounds: CGRect, scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        root.frame = bounds
        root.contentsScale = scale
        for layer in [tint, sheen] {
            layer.frame = bounds
        }
        let unitScale = CATransform3DMakeScale(
            max(bounds.width, 1) / Self.unitSpace,
            max(bounds.height, 1) / Self.unitSpace,
            1
        )
        aurora.position = .zero
        aurora.transform = unitScale

        field.frame = bounds
        cloudMask.frame = field.bounds
        cloudBase.frame = cloudMask.bounds
        clouds.position = .zero
        clouds.transform = unitScale
        let grid = Self.gridSize(for: bounds.size)
        if grid.columns != gridSize.columns || grid.rows != gridSize.rows {
            gridSize = grid
            columns.instanceCount = grid.columns
            rows.instanceCount = grid.rows
            applyGlyphColors()
        }
        rows.frame = field.bounds
        columns.frame = CGRect(x: 0, y: 0, width: bounds.width, height: Self.cellSize.height)

        scanline.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 1)
        scanlines.frame = bounds
        scanlines.instanceCount = Int((bounds.height / 3).rounded(.up))

        let beamHeight = min(220, max(bounds.height * 0.25, 80))
        beam.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: beamHeight)
        beam.position = CGPoint(x: bounds.midX, y: -beamHeight)
        updateBeamAnimation(height: bounds.height, beamHeight: beamHeight)

        if scale != atlasScale {
            atlasScale = scale
            cell.contentsScale = scale
            cell.contents = Self.glyphAtlas(scale: scale)
        }
    }

    func apply(dark: Bool, increaseContrast: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        isDark = dark
        let palette = ASCIIGlassPalette(dark: dark)

        tint.colors = palette.tint.map(\.cgColor)
        for (blob, color) in zip(auroraBlobs, palette.aurora) {
            blob.colors = [color.cgColor, color.withAlphaComponent(0).cgColor]
        }
        for blob in cloudBlobs {
            blob.colors = [NSColor.white.cgColor, NSColor.white.withAlphaComponent(0).cgColor]
        }
        applyGlyphColors()
        scanline.backgroundColor = palette.scanline.cgColor
        beam.colors = [palette.beam.withAlphaComponent(0), palette.beam, palette.beam.withAlphaComponent(0)]
            .map(\.cgColor)
        sheen.colors = [0, palette.sheenAlpha * 0.4, palette.sheenAlpha, palette.sheenAlpha * 0.4, 0]
            .map { NSColor.white.withAlphaComponent($0).cgColor }

        // Increase Contrast keeps only the glass and its tint behind the text.
        let decorative: Float = increaseContrast ? 0 : 1
        aurora.opacity = decorative
        field.opacity = decorative * palette.fieldOpacity
        scanlines.opacity = decorative
        beam.opacity = decorative
        sheen.opacity = decorative
    }

    /// A gradient across the columns, shading toward violet down the rows. The per-copy
    /// offsets depend on the grid size, so a resize recomputes them.
    private func applyGlyphColors() {
        let palette = ASCIIGlassPalette(dark: isDark)
        let columnCount = CGFloat(max(gridSize.columns, 1))
        columns.instanceColor = palette.glyphStart.cgColor
        columns
            .instanceRedOffset = Float((palette.glyphEnd.redComponent - palette.glyphStart.redComponent) / columnCount)
        columns.instanceGreenOffset =
            Float((palette.glyphEnd.greenComponent - palette.glyphStart.greenComponent) / columnCount)
        columns.instanceBlueOffset =
            Float((palette.glyphEnd.blueComponent - palette.glyphStart.blueComponent) / columnCount)
        rows.instanceColor = NSColor.white.cgColor
        rows.instanceGreenOffset = -0.25 / Float(max(gridSize.rows, 1))
    }

    /// Whether the aurora, glyphs, scanlines, beam and sheen show. Increase Contrast hides them.
    var showsDecoration: Bool {
        aurora.opacity > 0
    }

    /// The glyph cell's looping animations, for tests.
    var glyphAnimationKeys: [String] {
        cell.animationKeys() ?? []
    }

    // MARK: - Motion

    var isPaused: Bool {
        root.speed == 0
    }

    /// Freezes every animation on its current frame. The replicated ripple still shows a
    /// varied field, so a paused or Reduce Motion backdrop is a still image, not a blank.
    func pause() {
        guard !isPaused else { return }
        let now = root.convertTime(CACurrentMediaTime(), from: nil)
        root.speed = 0
        root.timeOffset = now
    }

    func resume() {
        guard isPaused else { return }
        let pausedTime = root.timeOffset
        root.speed = 1
        root.timeOffset = 0
        root.beginTime = 0
        root.beginTime = root.convertTime(CACurrentMediaTime(), from: nil) - pausedTime
    }
}

// MARK: - Animation setup and glyph geometry

extension ASCIIGlassArtwork {
    /// One blob's slow loop around a point, in the artwork's 1000-point unit space.
    private struct Drift {
        var center: CGPoint
        var radius: CGFloat
        var period: CFTimeInterval
    }

    private static func orbit(_ drift: Drift) -> CAAnimation {
        orbit(around: drift.center, radius: drift.radius, duration: drift.period)
    }

    static func gridSize(for size: CGSize) -> (columns: Int, rows: Int) {
        (
            columns: Int((size.width / cellSize.width).rounded(.up)) + 1,
            rows: Int((size.height / cellSize.height).rounded(.up)) + 1
        )
    }

    /// Glyph index for each ripple keyframe: mostly the resting dot, with a narrow crest.
    static func rippleGlyphIndices(samples: Int = 32) -> [Int] {
        (0 ..< samples).map { sample in
            let phase = Double(sample) / Double(samples)
            let crest = pow(max(0, cos(2 * Double.pi * phase)), 2.5)
            guard crest >= 0.04 else { return 0 }
            return min(glyphRamp.count - 1, 1 + Int((crest * Double(glyphRamp.count - 2)).rounded()))
        }
    }

    private func installAnimations() {
        let start = root.convertTime(CACurrentMediaTime(), from: nil) - 600

        let ripple = CAKeyframeAnimation(keyPath: "contentsRect")
        ripple.values = Self.rippleGlyphIndices().map { NSValue(rect: Self.contentsRect(glyph: $0)) }
        ripple.calculationMode = .discrete
        ripple.duration = Self.ripplePeriod
        cell.add(Self.looping(ripple, start: start, fps: 15), forKey: "ripple")
        cell.contentsRect = Self.contentsRect(glyph: 0)

        let brightness = CAKeyframeAnimation(keyPath: "opacity")
        brightness.values = (0 ..< 24).map { sample in
            let wave = 0.5 + 0.5 * sin(2 * Double.pi * Double(sample) / 24)
            return NSNumber(value: 0.4 + 0.6 * pow(wave, 1.5))
        }
        brightness.duration = Self.brightnessPeriod
        cell.add(Self.looping(brightness, start: start, fps: 15), forKey: "brightness")

        let drifts = [
            Drift(center: CGPoint(x: 220, y: 260), radius: 180, period: 38),
            Drift(center: CGPoint(x: 760, y: 420), radius: 220, period: 47),
            Drift(center: CGPoint(x: 420, y: 820), radius: 160, period: 31),
        ]
        for (index, drift) in drifts.enumerated() {
            auroraBlobs[index].add(Self.looping(Self.orbit(drift), start: start, fps: 24), forKey: "drift")
            let breathe = CABasicAnimation(keyPath: "transform.scale")
            breathe.fromValue = 0.85
            breathe.toValue = 1.2
            breathe.autoreverses = true
            breathe.duration = drift.period / 3
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            auroraBlobs[index].add(Self.looping(breathe, start: start, fps: 24), forKey: "breathe")
        }
        let cloudDrifts = [
            Drift(center: CGPoint(x: 300, y: 380), radius: 260, period: 29),
            Drift(center: CGPoint(x: 700, y: 640), radius: 240, period: 41),
            Drift(center: CGPoint(x: 520, y: 200), radius: 300, period: 53),
        ]
        for (index, drift) in cloudDrifts.enumerated() {
            cloudBlobs[index].add(Self.looping(Self.orbit(drift), start: start, fps: 24), forKey: "drift")
        }
        beamStart = start
    }

    private func updateBeamAnimation(height: CGFloat, beamHeight: CGFloat) {
        let sweep = CABasicAnimation(keyPath: "position.y")
        sweep.fromValue = -beamHeight
        sweep.toValue = height + beamHeight
        sweep.duration = 11
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        beam.add(Self.looping(sweep, start: beamStart, fps: 24), forKey: "sweep")
    }

    private func layOutAuroraBlobs() {
        let sizes: [CGFloat] = [760, 820, 640]
        for (blob, size) in zip(auroraBlobs, sizes) {
            blob.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        }
    }

    private func layOutCloudBlobs() {
        let sizes: [CGFloat] = [620, 700, 560]
        for (blob, size) in zip(cloudBlobs, sizes) {
            blob.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        }
    }

    private static func radialBlob() -> CAGradientLayer {
        let blob = CAGradientLayer()
        blob.type = .radial
        blob.startPoint = CGPoint(x: 0.5, y: 0.5)
        blob.endPoint = CGPoint(x: 1, y: 1)
        return blob
    }

    private static func orbit(around center: CGPoint, radius: CGFloat, duration: CFTimeInterval) -> CAAnimation {
        let path = CGPath(
            ellipseIn: CGRect(
                x: center.x - radius,
                y: center.y - radius * 0.7,
                width: radius * 2,
                height: radius * 1.4
            ),
            transform: nil
        )
        let orbit = CAKeyframeAnimation(keyPath: "position")
        orbit.path = path
        orbit.calculationMode = .paced
        orbit.duration = duration
        return orbit
    }

    private static func looping(_ animation: CAAnimation, start: CFTimeInterval, fps: Float) -> CAAnimation {
        animation.beginTime = start
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        animation.fillMode = .both
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: fps / 2, maximum: fps, preferred: fps)
        return animation
    }

    static func contentsRect(glyph index: Int) -> CGRect {
        let width = 1 / CGFloat(glyphRamp.count)
        return CGRect(x: CGFloat(index) * width, y: 0, width: width, height: 1)
    }

    /// One white glyph per cell, left to right in ramp order. The replicator tints them.
    static func glyphAtlas(scale: CGFloat) -> CGImage? {
        let cellPixels = CGSize(width: cellSize.width * scale, height: cellSize.height * scale)
        let width = Int(cellPixels.width) * glyphRamp.count
        let height = Int(cellPixels.height)
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let font = NSFont.monospacedSystemFont(ofSize: glyphFontSize * scale, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
        ]
        for (index, glyph) in glyphRamp.enumerated() {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: glyph, attributes: attributes))
            let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            let originX = CGFloat(index) * cellPixels.width + (cellPixels.width - bounds.width) / 2 - bounds.minX
            let originY = (cellPixels.height - bounds.height) / 2 - bounds.minY
            context.textPosition = CGPoint(x: originX.rounded(), y: originY.rounded())
            CTLineDraw(line, context)
        }
        return context.makeImage()
    }
}
