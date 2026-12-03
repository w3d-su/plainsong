import AppKit
import QuartzCore

/// A memoized glyph tile repeated by two `CAReplicatorLayer`s. The tile is
/// rendered only when its appearance or backing scale changes; motion is one
/// linear Core Animation transform, not a display-linked redraw.
@MainActor
final class ASCIIFrostGlyphField {
    enum Axis {
        case horizontal
        case vertical
    }

    let rootLayer = CALayer()

    private let axis: Axis
    private let seed: UInt64
    private let fontSize: CGFloat
    private let cellSize: CGFloat
    private let normalOpacity: Float
    private let duration: CFTimeInterval
    private let tileSize: CGFloat = 432

    private let horizontalReplicator = CAReplicatorLayer()
    private let verticalReplicator = CAReplicatorLayer()
    private let tileLayer = CALayer()
    private var tileKey: String?
    private var animationsEnabled = false

    init(
        axis: Axis,
        seed: UInt64,
        fontSize: CGFloat,
        cellSize: CGFloat,
        opacity: Float,
        duration: CFTimeInterval
    ) {
        self.axis = axis
        self.seed = seed
        self.fontSize = fontSize
        self.cellSize = cellSize
        normalOpacity = opacity
        self.duration = duration

        rootLayer.masksToBounds = true
        rootLayer.opacity = opacity

        verticalReplicator.instanceTransform = CATransform3DMakeTranslation(0, tileSize, 0)
        horizontalReplicator.instanceTransform = CATransform3DMakeTranslation(tileSize, 0, 0)
        horizontalReplicator.anchorPoint = .zero
        horizontalReplicator.position = .zero
        tileLayer.anchorPoint = .zero
        tileLayer.position = .zero
        tileLayer.frame = CGRect(x: 0, y: 0, width: tileSize, height: tileSize)
        tileLayer.contentsGravity = .resize

        verticalReplicator.addSublayer(horizontalReplicator)
        horizontalReplicator.addSublayer(tileLayer)
        rootLayer.addSublayer(verticalReplicator)
    }

    func update(
        bounds: CGRect,
        scale: CGFloat,
        colors: ASCIIFrostColors,
        animationsEnabled: Bool,
        dimmed: Bool
    ) {
        guard bounds.width > 0, bounds.height > 0 else { return }

        let nextKey = "\(colors.isDark)-\(colors.opaqueBase)-\(scale)"
        if tileKey != nextKey {
            tileKey = nextKey
            tileLayer.contents = makeTile(colors: colors, scale: scale)
            tileLayer.contentsScale = scale
        }

        rootLayer.frame = bounds
        rootLayer.opacity = dimmed ? 0.055 : normalOpacity

        horizontalReplicator.frame = CGRect(
            x: 0,
            y: 0,
            width: bounds.width + tileSize,
            height: tileSize
        )
        horizontalReplicator.instanceCount = max(1, Int(ceil((bounds.width + tileSize) / tileSize)))
        verticalReplicator.frame = CGRect(
            x: 0,
            y: -tileSize,
            width: bounds.width + tileSize,
            height: bounds.height + (tileSize * 2)
        )
        verticalReplicator.instanceCount = max(1, Int(ceil((bounds.height + (tileSize * 2)) / tileSize)))

        setAnimationsEnabled(animationsEnabled && !dimmed)
    }

    private func setAnimationsEnabled(_ enabled: Bool) {
        guard enabled != animationsEnabled else { return }
        animationsEnabled = enabled

        let key = "ascii-frost.drift"
        horizontalReplicator.removeAnimation(forKey: key)
        verticalReplicator.removeAnimation(forKey: key)
        guard enabled else { return }

        let animation = CABasicAnimation(
            keyPath: axis == .horizontal ? "transform.translation.x" : "transform.translation.y"
        )
        animation.fromValue = 0
        animation.toValue = -tileSize
        animation.duration = duration
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.timeOffset = CFTimeInterval(seed % 19)
        animation.isRemovedOnCompletion = false

        switch axis {
        case .horizontal:
            horizontalReplicator.add(animation, forKey: key)
        case .vertical:
            verticalReplicator.add(animation, forKey: key)
        }
    }

    private func makeTile(colors: ASCIIFrostColors, scale: CGFloat) -> CGImage? {
        let pixelWidth = Int(ceil(tileSize * scale))
        let pixelHeight = Int(ceil(tileSize * scale))
        guard pixelWidth > 0, pixelHeight > 0,
              let context = CGContext(
                  data: nil,
                  width: pixelWidth,
                  height: pixelHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            return nil
        }

        context.scaleBy(x: scale, y: scale)
        context.setShouldAntialias(true)

        let graphicsContext = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphicsContext
        defer {
            NSGraphicsContext.restoreGraphicsState()
        }

        let font = NSFont(name: "SFMono-Regular", size: fontSize)
            ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let strongAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(cgColor: colors.glyph) ?? NSColor.cyan,
        ]
        let dimAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(cgColor: colors.glyphDim) ?? NSColor.cyan,
        ]

        var random = DeterministicRandom(seed: seed)
        let cells = Int(ceil(tileSize / cellSize))
        for row in 0 ..< cells {
            for column in 0 ..< cells {
                guard random.next() % 100 < 46 else { continue }
                let glyph = ASCIIFrostPalette.glyphs[
                    Int(random.next() % UInt64(ASCIIFrostPalette.glyphs.count))
                ]
                let attributes = random.next() % 11 == 0 ? strongAttributes : dimAttributes
                let text = String(glyph)
                let size = text.size(withAttributes: attributes)
                let x = (CGFloat(column) * cellSize) + ((cellSize - size.width) / 2)
                let y = (CGFloat(row) * cellSize) + ((cellSize - size.height) / 2)
                text.draw(at: CGPoint(x: x, y: y), withAttributes: attributes)
            }
        }

        return context.makeImage()
    }
}

private struct DeterministicRandom {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }
}
