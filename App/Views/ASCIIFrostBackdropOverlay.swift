import AppKit
import QuartzCore

@MainActor
final class ASCIIFrostBackdropOverlay: NSView {
    private let contentLayer = CALayer()
    private let tintLayer = CAGradientLayer()
    private let scrimLayer = CALayer()
    private let auroraLayer = CALayer()
    private let auroraTeal = CAGradientLayer()
    private let auroraBlue = CAGradientLayer()
    private let auroraMint = CAGradientLayer()
    private let glyphFieldA = ASCIIFrostGlyphField(
        axis: .vertical,
        seed: 0x00A5_11CE,
        fontSize: 11,
        cellSize: 23,
        opacity: 0.88,
        duration: 48
    )
    private let glyphFieldB = ASCIIFrostGlyphField(
        axis: .horizontal,
        seed: 0x00F2_057A,
        fontSize: 8,
        cellSize: 29,
        opacity: 0.58,
        duration: 67
    )
    private let wordmarkLayer = CATextLayer()
    private let captionLayer = CATextLayer()
    private let shimmerLayer = CAGradientLayer()
    private let vignetteLayer = CAGradientLayer()

    private var lastAppearance: NSAppearance?
    private var lastScaleFactor: CGFloat = 0
    private var lastPolicy: ASCIIFrostMotionPolicy?
    private var animationsActive = false
    private var lastAnimationWidth: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(contentLayer)
        configureLayers()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override var isOpaque: Bool {
        false
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        contentLayer.frame = bounds
        updateLayerFrames()
        if let lastAppearance, lastScaleFactor > 0, let lastPolicy {
            apply(
                appearance: lastAppearance,
                scaleFactor: lastScaleFactor,
                policy: lastPolicy
            )
        }
    }

    func update(
        appearance: NSAppearance,
        scaleFactor: CGFloat,
        policy: ASCIIFrostMotionPolicy
    ) {
        apply(appearance: appearance, scaleFactor: scaleFactor, policy: policy)
    }

    private func configureLayers() {
        tintLayer.startPoint = CGPoint(x: 0.12, y: 0)
        tintLayer.endPoint = CGPoint(x: 0.88, y: 1)
        tintLayer.locations = [0, 0.52, 1]

        for layer in [auroraTeal, auroraBlue, auroraMint] {
            layer.type = .radial
            layer.startPoint = CGPoint(x: 0.5, y: 0.5)
            layer.endPoint = CGPoint(x: 1, y: 1)
            layer.locations = [0, 0.58, 1]
            auroraLayer.addSublayer(layer)
        }

        wordmarkLayer.alignmentMode = .right
        wordmarkLayer.truncationMode = .end
        wordmarkLayer.isWrapped = false
        wordmarkLayer.string = ASCIIFrostPalette.wordmark
        wordmarkLayer.contentsScale = 2

        captionLayer.alignmentMode = .right
        captionLayer.truncationMode = .end
        captionLayer.isWrapped = false
        captionLayer.string = ASCIIFrostPalette.caption
        captionLayer.contentsScale = 2

        shimmerLayer.startPoint = CGPoint(x: 0, y: 0.5)
        shimmerLayer.endPoint = CGPoint(x: 1, y: 0.5)
        shimmerLayer.locations = [0, 0.46, 0.5, 0.54, 1]

        vignetteLayer.type = .radial
        vignetteLayer.startPoint = CGPoint(x: 0.5, y: 0.48)
        vignetteLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        vignetteLayer.locations = [0, 0.6, 1]

        contentLayer.addSublayer(tintLayer)
        contentLayer.addSublayer(scrimLayer)
        contentLayer.addSublayer(auroraLayer)
        contentLayer.addSublayer(glyphFieldA.rootLayer)
        contentLayer.addSublayer(glyphFieldB.rootLayer)
        contentLayer.addSublayer(wordmarkLayer)
        contentLayer.addSublayer(captionLayer)
        contentLayer.addSublayer(shimmerLayer)
        contentLayer.addSublayer(vignetteLayer)
    }

    private func updateLayerFrames() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        tintLayer.frame = bounds
        scrimLayer.frame = bounds
        auroraLayer.frame = bounds
        let width = bounds.width
        let height = bounds.height
        auroraTeal.frame = CGRect(x: -width * 0.28, y: height * 0.30, width: width * 0.98, height: height * 0.92)
        auroraBlue.frame = CGRect(x: width * 0.44, y: height * 0.44, width: width * 0.92, height: height * 0.90)
        auroraMint.frame = CGRect(x: width * 0.22, y: -height * 0.36, width: width * 0.80, height: height * 0.86)
        glyphFieldA.rootLayer.frame = bounds
        glyphFieldB.rootLayer.frame = bounds

        let wordmarkSize = max(26, min(58, width * 0.042))
        wordmarkLayer.font = NSFont(name: "SFMono-Semibold", size: wordmarkSize)
        wordmarkLayer.frame = CGRect(
            x: 31,
            y: height - wordmarkSize - 43,
            width: max(0, width - 62),
            height: wordmarkSize + 8
        )
        let captionSize = max(8, min(10, wordmarkSize * 0.19))
        captionLayer.font = NSFont(name: "SFMono-Regular", size: captionSize)
        captionLayer.frame = CGRect(
            x: 31,
            y: height - wordmarkSize - 63,
            width: max(0, width - 62),
            height: 14
        )

        shimmerLayer.frame = CGRect(
            x: -width * 0.46,
            y: -height * 0.12,
            width: width * 0.72,
            height: height * 1.24
        )
        shimmerLayer.setAffineTransform(CGAffineTransform(rotationAngle: -0.19))
        vignetteLayer.frame = bounds
    }

    private func apply(
        appearance: NSAppearance,
        scaleFactor: CGFloat,
        policy: ASCIIFrostMotionPolicy
    ) {
        lastAppearance = appearance
        lastScaleFactor = scaleFactor
        lastPolicy = policy

        let colors = ASCIIFrostPalette.colors(
            for: appearance,
            opaqueBase: policy.usesOpaqueFallback
        )
        updateLayerFrames()
        let animations = policy.shouldAnimate && !policy.usesOpaqueFallback

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintLayer.colors = [colors.baseTop, colors.baseBottom, colors.baseTop]
        scrimLayer.backgroundColor = policy.usesOpaqueFallback ? NSColor.clear.cgColor : colors.scrim
        auroraTeal.colors = [
            colors.auroraTeal,
            colors.auroraTeal.copy(alpha: 0.45) ?? colors.auroraTeal,
            NSColor.clear.cgColor,
        ]
        auroraBlue.colors = [
            colors.auroraBlue,
            colors.auroraBlue.copy(alpha: 0.35) ?? colors.auroraBlue,
            NSColor.clear.cgColor,
        ]
        auroraMint.colors = [
            colors.auroraMint,
            colors.auroraMint.copy(alpha: 0.35) ?? colors.auroraMint,
            NSColor.clear.cgColor,
        ]
        wordmarkLayer.foregroundColor = colors.ink
        captionLayer.foregroundColor = colors.inkMuted
        shimmerLayer.colors = [
            NSColor.clear.cgColor,
            colors.shimmer,
            NSColor.clear.cgColor,
            colors.shimmer,
            NSColor.clear.cgColor,
        ]
        vignetteLayer.colors = [
            NSColor.clear.cgColor,
            colors.vignette.copy(alpha: 0.42) ?? colors.vignette,
            colors.vignette,
        ]
        wordmarkLayer.contentsScale = scaleFactor
        captionLayer.contentsScale = scaleFactor
        shimmerLayer.contentsScale = scaleFactor
        auroraLayer.opacity = policy.usesOpaqueFallback ? 0 : 1
        shimmerLayer.opacity = policy.usesOpaqueFallback ? 0 : 0.80
        vignetteLayer.opacity = policy.usesOpaqueFallback ? 0 : 0.95
        wordmarkLayer.opacity = policy.usesOpaqueFallback ? 0.11 : 0.17
        captionLayer.opacity = policy.usesOpaqueFallback ? 0.08 : 0.13
        CATransaction.commit()

        glyphFieldA.update(
            bounds: bounds,
            scale: scaleFactor,
            colors: colors,
            animationsEnabled: animations,
            dimmed: policy.usesOpaqueFallback
        )
        glyphFieldB.update(
            bounds: bounds,
            scale: scaleFactor,
            colors: colors,
            animationsEnabled: animations,
            dimmed: policy.usesOpaqueFallback
        )
        updateAnimations(enabled: animations)
    }

    private func updateAnimations(enabled: Bool) {
        guard enabled else {
            guard animationsActive else { return }
            for layer in [auroraTeal, auroraBlue, auroraMint, wordmarkLayer, captionLayer, shimmerLayer] {
                layer.removeAllAnimations()
            }
            animationsActive = false
            return
        }
        guard !animationsActive || abs(bounds.width - lastAnimationWidth) > 0.5 else { return }

        for layer in [auroraTeal, auroraBlue, auroraMint, wordmarkLayer, captionLayer, shimmerLayer] {
            layer.removeAllAnimations()
        }
        animationsActive = true
        lastAnimationWidth = bounds.width

        addDrift(
            to: auroraTeal,
            key: "ascii-frost.aurora.teal",
            from: CGPoint(x: -26, y: 4),
            to: CGPoint(x: 34, y: -16),
            duration: 29
        )
        addDrift(
            to: auroraBlue,
            key: "ascii-frost.aurora.blue",
            from: CGPoint(x: 18, y: 16),
            to: CGPoint(x: -32, y: -24),
            duration: 36
        )
        addDrift(
            to: auroraMint,
            key: "ascii-frost.aurora.mint",
            from: CGPoint(x: -20, y: -8),
            to: CGPoint(x: 26, y: 20),
            duration: 41
        )

        let wordmark = CABasicAnimation(keyPath: "opacity")
        wordmark.fromValue = 0.10
        wordmark.toValue = 0.21
        wordmark.duration = 9
        wordmark.autoreverses = true
        wordmark.repeatCount = .infinity
        wordmark.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        wordmarkLayer.add(wordmark, forKey: "ascii-frost.wordmark")

        let caption = CABasicAnimation(keyPath: "opacity")
        caption.fromValue = 0.07
        caption.toValue = 0.18
        caption.duration = 7
        caption.autoreverses = true
        caption.repeatCount = .infinity
        caption.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        captionLayer.add(caption, forKey: "ascii-frost.caption")

        let shimmer = CABasicAnimation(keyPath: "transform.translation.x")
        shimmer.fromValue = -bounds.width * 1.10
        shimmer.toValue = bounds.width * 1.10
        shimmer.duration = 15
        shimmer.repeatCount = .infinity
        shimmer.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        shimmerLayer.add(shimmer, forKey: "ascii-frost.shimmer")
    }

    private func addDrift(
        to layer: CALayer,
        key: String,
        from: CGPoint,
        to: CGPoint,
        duration: CFTimeInterval
    ) {
        let x = CABasicAnimation(keyPath: "transform.translation.x")
        x.fromValue = from.x
        x.toValue = to.x
        x.duration = duration
        x.autoreverses = true
        x.repeatCount = .infinity
        x.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(x, forKey: key)

        let y = CABasicAnimation(keyPath: "transform.translation.y")
        y.fromValue = from.y
        y.toValue = to.y
        y.duration = duration * 1.17
        y.autoreverses = true
        y.repeatCount = .infinity
        y.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(y, forKey: "\(key).y")
    }
}
