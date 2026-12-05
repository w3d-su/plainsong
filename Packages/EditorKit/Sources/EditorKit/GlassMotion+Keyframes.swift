import QuartzCore
import SwiftUI

extension GlassMotion {
    struct LightAnimations {
        let drift: CAKeyframeAnimation
        let breathe: CAKeyframeAnimation
        let swell: CAKeyframeAnimation?
    }

    func lightAnimations() -> [LightAnimations] {
        let orbAnimations = orbs.map { orb in
            LightAnimations(
                drift: drift(orb.drift.map(anchor), duration: orb.driftDuration),
                breathe: breathe(orb.breathe, duration: orb.breatheDuration),
                swell: nil
            )
        }
        let ring = LightAnimations(
            drift: drift(arc.drift.map(anchor), duration: arc.driftDuration),
            breathe: breathe(arc.breathe, duration: arc.breatheDuration),
            swell: swell(arc.swell, duration: arc.swellDuration)
        )
        return orbAnimations + [ring, ring]
    }

    /// A drift offset (top-leading, y down) as an anchor point in the unflipped layer.
    func anchor(_ offset: CGVector) -> CGPoint {
        CGPoint(x: 0.5 + offset.dx, y: 0.5 - offset.dy)
    }

    func drift(_ anchors: [CGPoint], duration: Double) -> CAKeyframeAnimation {
        let points = anchors.map { SIMD2(Double($0.x), Double($0.y)) }
        return animation("anchorPoint", duration: duration) { progress in
            let point = Self.cubicPoint(in: points, at: progress)
            return NSValue(point: CGPoint(x: point.x, y: point.y))
        }
    }

    func breathe(_ range: ClosedRange<Double>, duration: Double) -> CAKeyframeAnimation {
        animation("opacity", duration: duration) { progress in
            NSNumber(value: range.upperBound + progress * (range.lowerBound - range.upperBound))
        }
    }

    func swell(_ range: ClosedRange<Double>, duration: Double) -> CAKeyframeAnimation {
        animation("transform.scale", duration: duration) { progress in
            NSNumber(value: range.lowerBound + progress * (range.upperBound - range.lowerBound))
        }
    }

    /// One leg as discrete frames. Core Animation's discrete mode takes one more key time
    /// than values, from 0 to 1, and shows each value from its key time until the next, so
    /// frame `index` is the curve at `index / frameCount` and lasts one frame interval.
    /// The curve's end, at key time 1, is not a frame of its own: the leg turns back from
    /// the last frame, which the easing leaves within 0.03% of the way to the end.
    private func animation(_ keyPath: String, duration: Double, value: (Double) -> NSValue) -> CAKeyframeAnimation {
        let frameCount = max(1, Int((duration * Double(preferredFrameRate)).rounded()))
        let times = (0 ... frameCount).map { Double($0) / Double(frameCount) }
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.calculationMode = .discrete
        animation.keyTimes = times.map { NSNumber(value: $0) }
        animation.values = times.dropLast().map { value(UnitCurve.easeInOut.value(at: $0)) }
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.duration = duration
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        animation.preferredFrameRateRange = CAFrameRateRange(
            minimum: minimumFrameRate,
            maximum: maximumFrameRate,
            preferred: preferredFrameRate
        )
        return animation
    }

    private static func cubicPoint(in points: [SIMD2<Double>], at progress: Double) -> SIMD2<Double> {
        guard points.count > 1 else { return points.first ?? SIMD2(repeating: 0.5) }
        let position = progress * Double(points.count - 1)
        let index = min(Int(position), points.count - 2)
        let fraction = position - Double(index)
        let start = points[index]
        let end = points[index + 1]
        let startTangent = index == 0 ? end - start : (end - points[index - 1]) / 2
        let endTangent = index + 2 == points.count ? end - start : (points[index + 2] - start) / 2
        let complement = 1 - fraction
        let blend = fraction * fraction * (3 - 2 * fraction)
        let tangents = (startTangent * complement - endTangent * fraction) * (fraction * complement)
        return start + (end - start) * blend + tangents
    }
}
