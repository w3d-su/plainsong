import CoreGraphics
import QuartzCore
import SwiftUI

/// Relative geometry and slow discrete keyframe motion shared by glowing glass themes.
public struct GlassMotion: Equatable, Sendable {
    public struct Orb: Equatable, Sendable {
        public var center: CGPoint
        public var diameter: Double
        public var drift: [CGVector]
        public var driftDuration: Double
        public var breathe: ClosedRange<Double>
        public var breatheDuration: Double
    }

    public struct Arc: Equatable, Sendable {
        public var center: CGPoint
        public var radius: Double
        public var spectrum: ClosedRange<Double>
        public var halation: ClosedRange<Double>
        public var drift: [CGVector]
        public var driftDuration: Double
        public var swell: ClosedRange<Double>
        public var swellDuration: Double
        public var breathe: ClosedRange<Double>
        public var breatheDuration: Double
    }

    public var orbs: [Orb]
    public var arc: Arc
    public var minimumFrameRate: Float
    public var maximumFrameRate: Float
    public var preferredFrameRate: Float
}

public extension GlassMotion {
    static let standard = GlassMotion(
        orbs: [
            Orb(
                center: CGPoint(x: 0.16, y: 0.18), diameter: 1.0,
                drift: [
                    .zero,
                    CGVector(dx: 0.07, dy: -0.05),
                    CGVector(dx: 0.03, dy: 0.06),
                    CGVector(dx: -0.05, dy: 0.02),
                ],
                driftDuration: 31, breathe: 0.8 ... 1, breatheDuration: 11.5
            ),
            Orb(
                center: CGPoint(x: 0.88, y: 0.26), diameter: 0.86,
                drift: [
                    .zero,
                    CGVector(dx: -0.06, dy: 0.05),
                    CGVector(dx: -0.02, dy: -0.05),
                    CGVector(dx: 0.05, dy: 0.02),
                ],
                driftDuration: 37, breathe: 0.75 ... 1, breatheDuration: 14.5
            ),
            Orb(
                center: CGPoint(x: 0.72, y: 0.92), diameter: 0.92,
                drift: [
                    .zero,
                    CGVector(dx: 0.05, dy: -0.07),
                    CGVector(dx: -0.06, dy: -0.02),
                    CGVector(dx: 0.02, dy: 0.05),
                ],
                driftDuration: 41, breathe: 0.78 ... 1, breatheDuration: 15.5
            ),
            Orb(
                center: CGPoint(x: 0.06, y: 0.94), diameter: 0.74,
                drift: [
                    .zero,
                    CGVector(dx: 0.07, dy: 0.02),
                    CGVector(dx: 0.02, dy: -0.06),
                    CGVector(dx: -0.04, dy: -0.02),
                ],
                driftDuration: 27, breathe: 0.72 ... 1, breatheDuration: 9.5
            ),
        ],
        arc: Arc(
            center: CGPoint(x: -0.12, y: -0.36), radius: 1.05,
            spectrum: 0.58 ... 0.95, halation: 0.5 ... 1,
            drift: [.zero, CGVector(dx: 0.025, dy: -0.02), CGVector(dx: -0.015, dy: 0.025)],
            driftDuration: 33, swell: 0.97 ... 1.03, swellDuration: 23.5,
            breathe: 0.7 ... 1, breatheDuration: 18.5
        ),
        minimumFrameRate: 6, maximumFrameRate: 12, preferredFrameRate: 10
    )
}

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

    func anchor(_ offset: CGVector) -> CGPoint {
        CGPoint(x: 0.5 + offset.dx, y: 0.5 - offset.dy)
    }

    func drift(_ anchors: [CGPoint], duration: Double) -> CAKeyframeAnimation {
        let points = anchors.map { SIMD2(Double($0.x), Double($0.y)) }
        return animation("anchorPoint", duration: duration) { progress in
            let pt = Self.cubicPoint(in: points, at: progress)
            return NSValue(point: CGPoint(x: pt.x, y: pt.y))
        }
    }

    func breathe(_ range: ClosedRange<Double>, duration: Double) -> CAKeyframeAnimation {
        animation("opacity", duration: duration) {
            NSNumber(value: range.upperBound + $0 * (range.lowerBound - range.upperBound))
        }
    }

    func swell(_ range: ClosedRange<Double>, duration: Double) -> CAKeyframeAnimation {
        animation("transform.scale", duration: duration) {
            NSNumber(value: range.lowerBound + $0 * (range.upperBound - range.lowerBound))
        }
    }

    private func animation(_ keyPath: String, duration: Double, value: (Double) -> NSValue) -> CAKeyframeAnimation {
        let frameCount = max(1, Int((duration * Double(preferredFrameRate)).rounded()))
        let times = (0 ... frameCount).map { Double($0) / Double(frameCount) }
        let anim = CAKeyframeAnimation(keyPath: keyPath)
        anim.calculationMode = .discrete
        anim.keyTimes = times.map { NSNumber(value: $0) }
        anim.values = times.dropLast().map { value(UnitCurve.easeInOut.value(at: $0)) }
        anim.timingFunction = CAMediaTimingFunction(name: .linear)
        anim.duration = duration
        anim.autoreverses = true
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        anim.preferredFrameRateRange = CAFrameRateRange(
            minimum: minimumFrameRate, maximum: maximumFrameRate, preferred: preferredFrameRate
        )
        return anim
    }

    private static func cubicPoint(in points: [SIMD2<Double>], at progress: Double) -> SIMD2<Double> {
        guard points.count > 1 else { return points.first ?? SIMD2(repeating: 0.5) }
        let pos = progress * Double(points.count - 1)
        let idx = min(Int(pos), points.count - 2)
        let frac = pos - Double(idx)
        let start = points[idx], end = points[idx + 1]
        let t0 = idx == 0 ? end - start : (end - points[idx - 1]) / 2
        let t1 = idx + 2 == points.count ? end - start : (points[idx + 2] - start) / 2
        let comp = 1 - frac
        return start + (end - start) * (frac * frac * (3 - 2 * frac)) + (t0 * comp - t1 * frac) * (frac * comp)
    }
}
