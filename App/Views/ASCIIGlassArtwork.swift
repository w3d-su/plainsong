import AppKit
import QuartzCore

/// The ASCII Glass artwork: a color wash over the frosted desktop, slow aurora lights,
/// a field of ASCII glyphs with brightness ripples running diagonally through it,
/// an occasional CRT scan beam, and a diagonal glass sheen.
///
/// Every moving part is a looping Core Animation animation, so the render server plays
/// the field and the main thread does no per-frame work (agent.md §12). The ripple is one
/// glyph cell replicated over the grid by two nested `CAReplicatorLayer`s; each copy runs
/// the same keyframes a little later than its neighbour (`instanceDelay`), which turns a
/// single cell's wave into a wave travelling across the whole field.
@MainActor
final class ASCIIGlassArtwork {
    /// Resting-to-densest ASCII ramp. The field rests on the dot; ripple crests climb it.
    static let glyphRamp = [".", ":", "-", "=", "+", "*", "#", "%", "@"]
    static let cellSize = CGSize(width: 14, height: 20)
    static let glyphFontSize: CGFloat = 12
    /// Seconds of one density wave per cell, and the brightness wave's period. The two
    /// periods share no small multiple, so their interference never visibly repeats.
    static let ripplePeriod: CFTimeInterval = 6.4
    static let brightnessPeriod: CFTimeInterval = 7.3
    /// Per-instance animation delay across columns / rows: the wave travels down-right.
    static let columnDelay: CFTimeInterval = 0.12
    static let rowDelay: CFTimeInterval = 0.10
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

        // Patchy cloud mask: glyph density gathers in soft drifting islands instead of
        // covering the glass uniformly.
        cloudBase.backgroundColor = NSColor.white.withAlphaComponent(0.6).cgColor
        cloudMask.addSublayer(cloudBase)
        clouds.anchorPoint = .zero
        clouds.bounds = CGRect(x: 0, y: 0, width: Self.unitSpace, height: Self.unitSpace)
        cloudBlobs = (0 ..< 3).map { _ in Self.radialBlob() }
        cloudBlobs.forEach(clouds.addSublayer)
        cloudMask.addSublayer(clouds)
        field.mask = cloudMask
        root.addSublayer(field)

        beam.startPoint = CGPoint(x: 0.5, y: 0)
        beam.endPoint = CGPoint(x: 0.5, y: 1)
        root.addSublayer(beam)

        sheen.startPoint = CGPoint(x: 0, y: 0)
        sheen.endPoint = CGPoint(x: 1, y: 1)
        sheen.locations = [0, 0.38, 0.5, 0.62, 1]
        root.addSublayer(sheen)

        layOutBlobs(auroraBlobs, sizes: [780, 840, 640])
        layOutBlobs(cloudBlobs, sizes: [640, 720, 560])
        installAnimations()
    }

    // MARK: - Layout and appearance

    func layout(bounds: CGRect, scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        root.frame = bounds
        root.contentsScale = scale
        tint.frame = bounds
        sheen.frame = bounds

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

        let beamHeight = min(240, max(bounds.height * 0.22, 90))
        beam.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: beamHeight)
        beam.position = CGPoint(x: bounds.midX, y: -beamHeight)
        installBeamAnimation(height: bounds.height, beamHeight: beamHeight)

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
        beam.colors = [palette.beam.withAlphaComponent(0), palette.beam, palette.beam.withAlphaComponent(0)]
            .map(\.cgColor)
        sheen.colors = [0, palette.sheenAlpha * 0.4, palette.sheenAlpha, palette.sheenAlpha * 0.4, 0]
            .map { NSColor.white.withAlphaComponent($0).cgColor }

        // Increase Contrast keeps only the glass and its tint behind the text.
        let decorative: Float = increaseContrast ? 0 : 1
        aurora.opacity = decorative
        field.opacity = decorative * palette.fieldOpacity
        beam.opacity = decorative
        sheen.opacity = decorative
    }

    /// A gradient across the columns shading toward violet, dimming down the rows. The
    /// per-instance offsets depend on the grid size, so a resize recomputes them.
    private func applyGlyphColors() {
        let palette = ASCIIGlassPalette(dark: isDark)
        let columnCount = CGFloat(max(gridSize.columns, 1))
        columns.instanceColor = palette.glyphStart.cgColor
        columns.instanceRedOffset = Float((palette.glyphEnd.redComponent - palette.glyphStart.redComponent) / columnCount)
        columns.instanceGreenOffset =
            Float((palette.glyphEnd.greenComponent - palette.glyphStart.greenComponent) / columnCount)
        columns.instanceBlueOffset =
            Float((palette.glyphEnd.blueComponent - palette.glyphStart.blueComponent) / columnCount)
        rows.instanceColor = NSColor.white.cgColor
        rows.instanceGreenOffset = -palette.glyphRowDimming / Float(max(gridSize.rows, 1))
    }

    // MARK: - Motion

    var isPaused: Bool {
        root.speed == 0
    }

    /// Freezes every animation on its current frame. A frozen ripple still shows a varied
    /// field, so a paused (or Reduce Motion) backdrop is a still image, never a blank.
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

    static func gridSize(for size: CGSize) -> (columns: Int, rows: Int) {
        (
            columns: Int((size.width / cellSize.width).rounded(.up)) + 1,
            rows: Int((size.height / cellSize.height).rounded(.up)) + 1
        )
    }

    /// Glyph index per keyframe over one wave: resting dot almost everywhere, with a
    /// narrow crest that climbs the ramp and falls back. Discrete calculation, so the
    /// cell flips characters instead of cross-fading them.
    static func rippleGlyphIndices(samples: Int = 36) -> [Int] {
        (0 ..< samples).map { sample in
            let phase = Double(sample) / Double(samples)
            let crest = pow(max(0, cos(2 * Double.pi * phase)), 3.5)
            guard crest >= 0.14 else { return 0 }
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
            return NSNumber(value: 0.6 + 0.4 * pow(wave, 1.4))
        }
        brightness.duration = Self.brightnessPeriod
        cell.add(Self.looping(brightness, start: start, fps: 15), forKey: "brightness")

        let auroraDrifts: [(CGPoint, CGFloat, CFTimeInterval)] = [
            (CGPoint(x: 240, y: 280), 190, 41),
            (CGPoint(x: 750, y: 430), 230, 53),
            (CGPoint(x: 430, y: 800), 170, 34),
        ]
        for (index, (center, radius, period)) in auroraDrifts.enumerated() {
            auroraBlobs[index].add(
                Self.looping(Self.orbit(around: center, radius: radius, duration: period), start: start, fps: 24),
                forKey: "drift"
            )
            let breathe = CABasicAnimation(keyPath: "transform.scale")
            breathe.fromValue = 0.85
            breathe.toValue = 1.18
            breathe.autoreverses = true
            breathe.duration = period / 3
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            auroraBlobs[index].add(Self.looping(breathe, start: start, fps: 24), forKey: "breathe")
        }

        let cloudDrifts: [(CGPoint, CGFloat, CFTimeInterval)] = [
            (CGPoint(x: 310, y: 390), 270, 29),
            (CGPoint(x: 700, y: 630), 250, 43),
            (CGPoint(x: 520, y: 210), 310, 59),
        ]
        for (index, (center, radius, period)) in cloudDrifts.enumerated() {
            cloudBlobs[index].add(
                Self.looping(Self.orbit(around: center, radius: radius, duration: period), start: start, fps: 24),
                forKey: "drift"
            )
        }
        beamStart = start
    }

    /// The beam sweeps down over roughly the first half of the cycle, then rests offscreen,
    /// so the glass brightens occasionally instead of constantly.
    private func installBeamAnimation(height: CGFloat, beamHeight: CGFloat) {
        let sweep = CAKeyframeAnimation(keyPath: "position.y")
        sweep.values = [-beamHeight, height + beamHeight, height + beamHeight]
        sweep.keyTimes = [0, 0.45, 1]
        sweep.duration = 14
        sweep.timingFunctions = [
            CAMediaTimingFunction(name: .easeInEaseOut),
            CAMediaTimingFunction(name: .linear),
        ]
        beam.add(Self.looping(sweep, start: beamStart, fps: 24), forKey: "sweep")
    }

    private func layOutBlobs(_ blobs: [CAGradientLayer], sizes: [CGFloat]) {
        for (blob, size) in zip(blobs, sizes) {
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

    /// One white glyph per cell, left to right in ramp order. The replicator tints copies
    /// through `instanceColor`; `contentsRect` selects which glyph a copy shows.
    static func glyphAtlas(scale: CGFloat) -> CGImage? {
        let cellPixels = CGSize(width: cellSize.width * scale, height: cellSize.height * scale)
        let width = Int(cellPixels.width) * glyphRamp.count
        let height = Int(cellPixels.height)
        guard width > 0, height > 0, let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let font = NSFont.monospacedSystemFont(ofSize: glyphFontSize * scale, weight: .medium)
        for (index, glyph) in glyphRamp.enumerated() {
            // Alpha is baked per glyph: the resting dot whispers while crest glyphs reach
            // full ink, so the quiet field stays calm and only ripples read as waves.
            let ink = index == 0 ? 0.2 : min(1, 0.55 + 0.15 * CGFloat(index))
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.white.withAlphaComponent(ink),
            ]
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
