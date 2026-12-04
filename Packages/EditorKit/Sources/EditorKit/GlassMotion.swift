import CoreGraphics

/// Where the glass themes' light sits and how slowly it moves. Shared by every palette with a glow.
///
/// Geometry is relative to the backdrop, so a resize rescales it without restarting the
/// animations: positions are unit coordinates (origin top-leading, y down), sizes are
/// fractions of the backdrop's longer side, and drift moves a layer's anchor point, which
/// is measured in the layer's own (already relative) size. Every leg lasts tens of
/// seconds and eases in and out, so the light breathes rather than moves.
public struct GlassMotion: Equatable, Sendable {
    public struct Orb: Equatable, Sendable {
        /// Center in unit coordinates, origin top-leading.
        public var center: CGPoint
        /// Diameter as a fraction of the backdrop's longer side.
        public var diameter: Double
        /// Anchor-point offsets the orb drifts through and back, in fractions of its diameter.
        public var drift: [CGVector]
        /// Seconds from the first drift offset to the last; the way back takes as long.
        public var driftDuration: Double
        public var breathe: ClosedRange<Double>
        /// Seconds from the dimmest to the brightest opacity.
        public var breatheDuration: Double
    }

    /// The dispersed light: a soft spectral arc, part of a ring whose center lies outside
    /// the backdrop, inside a wider warm halation ring.
    public struct Arc: Equatable, Sendable {
        /// Ring center in unit coordinates, origin top-leading. Usually outside 0...1.
        public var center: CGPoint
        /// Outer radius of the ring layer, as a fraction of the backdrop's longer side.
        public var radius: Double
        /// Where the spectrum lies across the ring, as fractions of `radius`.
        public var spectrum: ClosedRange<Double>
        /// Where the warm halation glow lies, as fractions of `radius`.
        public var halation: ClosedRange<Double>
        /// Anchor-point offsets, in fractions of the ring's diameter.
        public var drift: [CGVector]
        public var driftDuration: Double
        /// The ring's scale swells between these values, so the arc slides in and out.
        public var swell: ClosedRange<Double>
        public var swellDuration: Double
        public var breathe: ClosedRange<Double>
        public var breatheDuration: Double
    }

    public var orbs: [Orb]
    public var arc: Arc
    /// Frames per second the backdrop asks Core Animation for while it moves; light this soft
    /// needs no more. Over the blur, halving the rate did not measurably lower the window
    /// server's work (`docs/perf/2026-12-04-glass-theme-backdrop.md`).
    public var minimumFrameRate: Float
    public var maximumFrameRate: Float
    public var preferredFrameRate: Float
}

public extension GlassMotion {
    static let standard = GlassMotion(
        orbs: [
            Orb(
                center: CGPoint(x: 0.16, y: 0.18),
                diameter: 1.0,
                drift: [CGVector(dx: 0, dy: 0), CGVector(dx: 0.07, dy: -0.05), CGVector(dx: 0.03, dy: 0.06),
                        CGVector(dx: -0.05, dy: 0.02)],
                driftDuration: 31,
                breathe: 0.8 ... 1,
                breatheDuration: 11.5
            ),
            Orb(
                center: CGPoint(x: 0.88, y: 0.26),
                diameter: 0.86,
                drift: [CGVector(dx: 0, dy: 0), CGVector(dx: -0.06, dy: 0.05), CGVector(dx: -0.02, dy: -0.05),
                        CGVector(dx: 0.05, dy: 0.02)],
                driftDuration: 37,
                breathe: 0.75 ... 1,
                breatheDuration: 14.5
            ),
            Orb(
                center: CGPoint(x: 0.72, y: 0.92),
                diameter: 0.92,
                drift: [CGVector(dx: 0, dy: 0), CGVector(dx: 0.05, dy: -0.07), CGVector(dx: -0.06, dy: -0.02),
                        CGVector(dx: 0.02, dy: 0.05)],
                driftDuration: 41,
                breathe: 0.78 ... 1,
                breatheDuration: 15.5
            ),
            Orb(
                center: CGPoint(x: 0.06, y: 0.94),
                diameter: 0.74,
                drift: [CGVector(dx: 0, dy: 0), CGVector(dx: 0.07, dy: 0.02), CGVector(dx: 0.02, dy: -0.06),
                        CGVector(dx: -0.04, dy: -0.02)],
                driftDuration: 27,
                breathe: 0.72 ... 1,
                breatheDuration: 9.5
            ),
        ],
        arc: Arc(
            center: CGPoint(x: -0.12, y: -0.36),
            radius: 1.05,
            spectrum: 0.58 ... 0.95,
            halation: 0.5 ... 1,
            drift: [CGVector(dx: 0, dy: 0), CGVector(dx: 0.025, dy: -0.02), CGVector(dx: -0.015, dy: 0.025)],
            driftDuration: 33,
            swell: 0.97 ... 1.03,
            swellDuration: 23.5,
            breathe: 0.7 ... 1,
            breatheDuration: 18.5
        ),
        // The largest orb moves up to about 34 pt a second in a 1280 pt window, but the light
        // is so soft that a frame every 0.1 s changes a pixel by at most about one level in
        // 8 bits (a third of one in light glass).
        minimumFrameRate: 6,
        maximumFrameRate: 12,
        preferredFrameRate: 10
    )
}
