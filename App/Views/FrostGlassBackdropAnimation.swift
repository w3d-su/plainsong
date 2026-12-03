import AppKit
import QuartzCore

extension FrostGlassBackdropNSView {
    func installAnimations() {
        installGlyphAnimations()
        installAuroraAnimation()
    }

    func installGlyphAnimations() {
        let drift = CABasicAnimation(keyPath: "transform.translation.y")
        drift.fromValue = 0
        drift.toValue = -76
        drift.duration = 34
        drift.repeatCount = .infinity
        drift.timingFunction = CAMediaTimingFunction(name: .linear)
        glyphCellReplicator.add(drift, forKey: "frost.glyphDrift")

        let twinkle = CABasicAnimation(keyPath: "opacity")
        twinkle.fromValue = 0.55
        twinkle.toValue = 1
        twinkle.duration = 3.2
        twinkle.autoreverses = true
        twinkle.repeatCount = .infinity
        twinkle.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        glyphField.add(twinkle, forKey: "frost.glyphTwinkle")
    }

    func installAuroraAnimation() {
        let auroraPan = CABasicAnimation(keyPath: "startPoint")
        auroraPan.fromValue = CGPoint(x: 0.05, y: 0.05)
        auroraPan.toValue = CGPoint(x: 0.65, y: 0.35)
        auroraPan.duration = 16
        auroraPan.autoreverses = true
        auroraPan.repeatCount = .infinity
        auroraPan.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        auroraLayer.add(auroraPan, forKey: "frost.auroraPan")
    }

    func installBeamAnimation() {
        let bounds = bounds
        guard bounds.width > 0 else { return }
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = -bounds.width * 0.5
        sweep.toValue = bounds.width * 1.5
        sweep.duration = 13
        sweep.repeatCount = .infinity
        sweep.timingFunction = CAMediaTimingFunction(name: .linear)
        beamLayer.add(sweep, forKey: "frost.beamSweep")
    }
}
