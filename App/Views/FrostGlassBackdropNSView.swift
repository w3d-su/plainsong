import AppKit
import QuartzCore

@MainActor
final class FrostGlassBackdropNSView: NSView {
    static let glyphs = Array("· : - = + * # % @")

    let effectView = NSVisualEffectView()
    let decorativeRoot = CALayer()
    let auroraLayer = CAGradientLayer()
    let glyphField = CALayer()
    let glyphRowReplicator = CAReplicatorLayer()
    let glyphCellReplicator = CAReplicatorLayer()
    let glyphCell = CATextLayer()
    let scanlineLayer = CALayer()
    let beamLayer = CAGradientLayer()
    var isPaused = false
    var pausedTime: CFTimeInterval?
    nonisolated(unsafe) var observations: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    var isAnimationEnabled = true {
        didSet {
            guard isAnimationEnabled != oldValue else { return }
            recomputePauseState()
        }
    }

    var decorativeLayersAreHidden: Bool {
        get { decorativeRoot.isHidden }
        set { decorativeRoot.isHidden = newValue }
    }

    static func shouldPauseAnimation(
        isAnimationEnabled: Bool,
        reducesMotion: Bool,
        increasesContrast: Bool,
        isLowPowerModeEnabled: Bool,
        isWindowVisible: Bool
    ) -> Bool {
        !isAnimationEnabled
            || reducesMotion
            || increasesContrast
            || isLowPowerModeEnabled
            || !isWindowVisible
    }

    init(isAnimationEnabled: Bool) {
        self.isAnimationEnabled = isAnimationEnabled
        super.init(frame: .zero)
        configureHierarchy()
        observeEnvironmentChanges()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    deinit {
        observations.forEach { center, token in
            center.removeObserver(token)
        }
    }

    func addObservationToken(_ token: NSObjectProtocol, center: NotificationCenter) {
        observations.append((center, token))
    }

    override var isFlipped: Bool {
        true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        recomputePauseState()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layoutBackdropLayers()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearanceColors()
    }

    override func layout() {
        super.layout()
        layoutBackdropLayers()
    }

    func recomputePauseState() {
        let increasesContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        decorativeLayersAreHidden = increasesContrast
        let shouldPause = Self.shouldPauseAnimation(
            isAnimationEnabled: isAnimationEnabled,
            reducesMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            increasesContrast: increasesContrast,
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
            isWindowVisible: window == nil || window?.occlusionState.contains(.visible) == true
        )
        let animationLayer = layer

        if shouldPause, !isPaused {
            pausedTime = animationLayer?.convertTime(CACurrentMediaTime(), from: nil)
            animationLayer?.speed = 0
            isPaused = true
            return
        }

        guard !shouldPause else { return }
        guard isPaused else { return }
        if let pausedTime,
           let currentTime = animationLayer?.convertTime(CACurrentMediaTime(), from: nil)
        {
            animationLayer?.beginTime += currentTime - pausedTime
        }
        animationLayer?.speed = 1
        isPaused = false
        pausedTime = nil
    }
}

private extension FrostGlassBackdropNSView {
    func configureHierarchy() {
        wantsLayer = true
        configureEffectView()

        guard let hostLayer = layer else { return }
        decorativeRoot.frame = bounds
        hostLayer.addSublayer(decorativeRoot)
        configureAuroraLayer()
        configureGlyphField()
        configureScanlinesAndBeam()
        applyAppearanceColors()
        layoutBackdropLayers()
        installAnimations()
        recomputePauseState()
    }

    func configureEffectView() {
        effectView.material = .underWindowBackground
        effectView.blendingMode = .behindWindow
        effectView.state = .followsWindowActiveState
        addSubview(effectView, positioned: .below, relativeTo: nil)
    }

    func configureAuroraLayer() {
        auroraLayer.type = .radial
        auroraLayer.startPoint = CGPoint(x: 0, y: 0)
        auroraLayer.endPoint = CGPoint(x: 1, y: 1)
        decorativeRoot.addSublayer(auroraLayer)
    }

    func configureGlyphField() {
        glyphCell.string = Self.glyphs.map(String.init).joined(separator: " ")
        glyphCell.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .ultraLight)
        glyphCell.fontSize = 13
        glyphCell.alignmentMode = .left
        glyphCell.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        glyphRowReplicator.instanceCount = 14
        glyphRowReplicator.instanceTransform = CATransform3DMakeTranslation(90, 0, 0)
        glyphCellReplicator.instanceCount = 20
        glyphCellReplicator.instanceTransform = CATransform3DMakeTranslation(0, 38, 0)
        glyphCellReplicator.instanceAlphaOffset = -0.006
        glyphRowReplicator.addSublayer(glyphCell)
        glyphCellReplicator.addSublayer(glyphRowReplicator)
        glyphField.addSublayer(glyphCellReplicator)
        decorativeRoot.addSublayer(glyphField)
    }

    func configureScanlinesAndBeam() {
        decorativeRoot.addSublayer(scanlineLayer)
        beamLayer.startPoint = CGPoint(x: 0, y: 0)
        beamLayer.endPoint = CGPoint(x: 1, y: 0)
        decorativeRoot.addSublayer(beamLayer)
    }

    func layoutBackdropLayers() {
        let bounds = bounds
        guard !bounds.isEmpty else { return }
        effectView.frame = bounds
        decorativeRoot.frame = bounds
        auroraLayer.frame = bounds
        glyphField.frame = bounds
        glyphCellReplicator.frame = bounds
        glyphCell.frame = CGRect(x: 0, y: 0, width: 90, height: 38)
        scanlineLayer.frame = bounds
        beamLayer.frame = CGRect(x: 0, y: 0, width: bounds.width * 0.5, height: bounds.height)
        installBeamAnimation()
    }
}
