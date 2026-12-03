import AppKit
import SwiftUI

/// Frosted desktop glass, a drifting ASCII field, aurora, scanlines, and a beam.
///
/// Motion is Core Animation on layers created once. Reduce Motion, Low Power Mode,
/// and an occluded window freeze the current frame. There is no timer and no
/// per-frame work on the main thread.
struct ASCIIGlassBackdrop: NSViewRepresentable {
    var animates: Bool

    func makeNSView(context _: Context) -> ASCIIGlassBackdropView {
        let view = ASCIIGlassBackdropView()
        view.userWantsAnimation = animates
        return view
    }

    func updateNSView(_ view: ASCIIGlassBackdropView, context _: Context) {
        view.userWantsAnimation = animates
        view.applyMotionPolicy()
    }
}

final class ASCIIGlassBackdropView: NSView {
    var userWantsAnimation = true

    private let effectView = NSVisualEffectView()
    private let artView = NSView()
    private let glyphField: CAReplicatorLayer
    private let auroraLayers: [CAGradientLayer]
    private let scanlineLayer = ASCIIGlassField.scanlines()
    private let vignetteLayer = ASCIIGlassField.vignette()
    private let beamLayer = ASCIIGlassField.beam()
    private let motionObservers = ASCIIGlassObserverBag()
    private var didInstallMotion = false
    /// `nil` until the first policy application, so a still frame still pauses
    /// layers that were created running.
    private var appliedAnimation: Bool?
    private var placedSize = CGSize.zero

    override init(frame frameRect: NSRect) {
        let tile = ASCIIGlassField.glyphTile()
        glyphField = ASCIIGlassField.glyphField(tile: tile)
        auroraLayers = [
            ASCIIGlassField.aurora(
                color: NSColor(srgbRed: 0.12, green: 0.85, blue: 0.55, alpha: 0.55),
                diameter: 520
            ),
            ASCIIGlassField.aurora(
                color: NSColor(srgbRed: 0.20, green: 0.45, blue: 0.95, alpha: 0.40),
                diameter: 440
            ),
            ASCIIGlassField.aurora(
                color: NSColor(srgbRed: 0.78, green: 0.95, blue: 0.35, alpha: 0.28),
                diameter: 360
            ),
        ]
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true

        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .followsWindowActiveState
        effectView.appearance = NSAppearance(named: .darkAqua)
        effectView.autoresizingMask = [.width, .height]
        addSubview(effectView)

        artView.wantsLayer = true
        artView.layer?.backgroundColor = NSColor(
            srgbRed: 0.015, green: 0.055, blue: 0.040, alpha: 0.62
        ).cgColor
        artView.autoresizingMask = [.width, .height]
        addSubview(artView)

        guard let artLayer = artView.layer else { return }
        artLayer.masksToBounds = true
        for aurora in auroraLayers {
            artLayer.addSublayer(aurora)
        }
        artLayer.addSublayer(glyphField)
        artLayer.addSublayer(scanlineLayer)
        artLayer.addSublayer(vignetteLayer)
        artLayer.addSublayer(beamLayer)
        observeMotionChanges()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        effectView.frame = bounds
        artView.frame = bounds
        scanlineLayer.frame = bounds
        vignetteLayer.frame = bounds
        placeStillLayersIfNeeded()
        installMotionIfNeeded()
        applyMotionPolicy()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeOcclusion()
        applyMotionPolicy()
    }

    func applyMotionPolicy() {
        let policy = ASCIIGlassMotion(
            userWantsAnimation: userWantsAnimation,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            windowOccluded: window?.occlusionState.contains(.visible) != true
        )
        setAnimating(policy.animates)
    }

    /// Positions the still layers once per size. Repeating this every layout would
    /// reset the model position under the running animations.
    private func placeStillLayersIfNeeded() {
        guard bounds.size != placedSize, bounds.width > 1, bounds.height > 1 else { return }
        placedSize = bounds.size
        let anchors = [
            CGPoint(x: bounds.width * 0.2, y: bounds.height * 0.75),
            CGPoint(x: bounds.width * 0.78, y: bounds.height * 0.35),
            CGPoint(x: bounds.width * 0.5, y: bounds.height * 0.12),
        ]
        for (aurora, anchor) in zip(auroraLayers, anchors) {
            aurora.position = anchor
        }
        beamLayer.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: 18)
        beamLayer.position = CGPoint(x: bounds.midX, y: 0)
        if didInstallMotion {
            beamLayer.removeAnimation(forKey: "sweep")
            addBeamSweep()
        }
    }

    private func installMotionIfNeeded() {
        guard !didInstallMotion, bounds.width > 1, bounds.height > 1 else { return }
        didInstallMotion = true

        let drift = CABasicAnimation(keyPath: "transform.translation.y")
        drift.fromValue = 0
        drift.toValue = -ASCIIGlassField.tileSize.height
        drift.duration = 36
        drift.repeatCount = .infinity
        drift.timingFunction = CAMediaTimingFunction(name: .linear)
        drift.isRemovedOnCompletion = false
        glyphField.add(drift, forKey: "drift")

        let sway = CABasicAnimation(keyPath: "transform.translation.x")
        sway.fromValue = 0
        sway.toValue = 18
        sway.duration = 22
        sway.autoreverses = true
        sway.repeatCount = .infinity
        sway.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sway.isRemovedOnCompletion = false
        glyphField.add(sway, forKey: "sway")

        let drifts = [
            CGPoint(x: 70, y: -48),
            CGPoint(x: -56, y: 40),
            CGPoint(x: 36, y: 64),
        ]
        for (aurora, driftPoint) in zip(auroraLayers, drifts) {
            let wander = CABasicAnimation(keyPath: "position")
            wander.byValue = NSValue(point: driftPoint)
            wander.autoreverses = true
            wander.duration = 18
            wander.repeatCount = .infinity
            wander.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            wander.isRemovedOnCompletion = false
            aurora.add(wander, forKey: "wander")
        }

        addBeamSweep()
    }

    private func addBeamSweep() {
        let sweep = CABasicAnimation(keyPath: "position.y")
        sweep.fromValue = bounds.height + 20
        sweep.toValue = -20
        sweep.duration = 9
        sweep.repeatCount = .infinity
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sweep.isRemovedOnCompletion = false
        beamLayer.add(sweep, forKey: "sweep")
    }

    private func setAnimating(_ animates: Bool) {
        guard didInstallMotion, let layer = artView.layer, appliedAnimation != animates else { return }
        appliedAnimation = animates
        if animates {
            let paused = layer.timeOffset
            layer.speed = 1
            layer.timeOffset = 0
            layer.beginTime = 0
            layer.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) - paused
        } else {
            let paused = layer.convertTime(CACurrentMediaTime(), from: nil)
            layer.speed = 0
            layer.timeOffset = paused
        }
    }

    private func observeMotionChanges() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            .NSProcessInfoPowerStateDidChange,
        ]
        for name in names {
            let source: NotificationCenter = name == NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
                ? NSWorkspace.shared.notificationCenter
                : center
            motionObservers.add(source.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.applyMotionPolicy()
                }
            })
        }
    }

    private func observeOcclusion() {
        guard let window else {
            motionObservers.replaceOcclusion(nil)
            return
        }
        motionObservers.replaceOcclusion(NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyMotionPolicy()
            }
        })
    }
}

/// Owns notification tokens so the view's nonisolated `deinit` does not touch them.
private final class ASCIIGlassObserverBag: @unchecked Sendable {
    private let center = NotificationCenter.default
    private var tokens: [NSObjectProtocol] = []
    private var occlusion: NSObjectProtocol?

    func add(_ token: NSObjectProtocol) {
        tokens.append(token)
    }

    func replaceOcclusion(_ token: NSObjectProtocol?) {
        if let occlusion {
            center.removeObserver(occlusion)
        }
        occlusion = token
    }

    deinit {
        for token in tokens {
            center.removeObserver(token)
        }
        if let occlusion {
            center.removeObserver(occlusion)
        }
    }
}
