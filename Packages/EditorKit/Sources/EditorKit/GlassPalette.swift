import CoreGraphics
import Foundation
import QuartzCore
import SwiftUI

/// Straight-alpha sRGB color. Plain value so glass palettes are `Sendable` and contrast-testable.
public struct GlassRGBA: Equatable, Sendable {
    public var red, green, blue, alpha: Double
    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public init(hex: UInt32, alpha: Double = 1) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255, alpha: alpha
        )
    }

    public func withAlpha(_ alpha: Double) -> GlassRGBA {
        .init(red: red, green: green, blue: blue, alpha: alpha)
    }

    public var cgColor: CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    /// Source-over in gamma-encoded sRGB, which is how the window server blends the layers.
    public func composited(over bg: GlassRGBA) -> GlassRGBA {
        let outA = alpha + bg.alpha * (1 - alpha)
        guard outA > 0 else { return .init(red: 0, green: 0, blue: 0, alpha: 0) }
        let mix = { (top: Double, bot: Double) in (top * alpha + bot * bg.alpha * (1 - alpha)) / outA }
        return .init(red: mix(red, bg.red), green: mix(green, bg.green), blue: mix(blue, bg.blue), alpha: outA)
    }

    /// WCAG 2.x relative luminance of the opaque color.
    public var relativeLuminance: Double {
        let lin = { (val: Double) in val <= 0.040_45 ? val / 12.92 : pow((val + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(red) + 0.7152 * lin(green) + 0.0722 * lin(blue)
    }
}

/// The glass editor themes (project-reference.md §11).
public enum GlassTheme: String, CaseIterable, Sendable { case glacier, dusk, frosted }

/// Colors of one glass theme for one appearance (`GlassContrastTests` enforces ≥4.5:1 / ≥3:1).
public struct GlassPalette: Equatable, Sendable {
    public enum Variant: Equatable, Sendable { case light, dark }
    public struct Orb: Equatable, Sendable { public var color: GlassRGBA }

    /// Colored light drifting under the glass.
    public struct Glow: Equatable, Sendable {
        public var orbs: [Orb], orbCore: Double, orbHalation: GlassRGBA
        public var spectrum: [GlassRGBA], arcHalation: GlassRGBA
    }

    public struct Text: Equatable, Sendable {
        public var text, muted, heading, link: GlassRGBA
        public var code, codeBackground, frontmatter, frontmatterBackground, listMarker: GlassRGBA
        public var tsxKeyword, tsxString, tsxTag, tsxAttribute, tsxPunctuation, selection, caret: GlassRGBA

        public var readableForegrounds: [(name: String, color: GlassRGBA)] {
            [
                ("text", text), ("muted", muted), ("heading", heading), ("link", link), ("code", code),
                ("frontmatter", frontmatter), ("listMarker", listMarker), ("tsxKeyword", tsxKeyword),
                ("tsxString", tsxString), ("tsxTag", tsxTag), ("tsxAttribute", tsxAttribute),
                ("tsxPunctuation", tsxPunctuation),
            ]
        }
    }

    public var theme: GlassTheme, variant: Variant, blurLimit: Double, glow: Glow?
    public var veil, sheen: GlassRGBA, grainOpacity: Double, text: Text

    public static func palette(for theme: GlassTheme, variant: Variant) -> GlassPalette {
        switch (theme, variant) {
        case (.glacier, .light): glacierLight
        case (.glacier, .dark): glacierDark
        case (.dusk, .light): duskLight
        case (.dusk, .dark): duskDark
        case (.frosted, .light): frostedLight
        case (.frosted, .dark): frostedDark
        }
    }

    /// Every palette, for tests and checks that must cover them all.
    public static let all: [GlassPalette] = GlassTheme.allCases.flatMap { theme in
        [Variant.light, .dark].map { palette(for: theme, variant: $0) }
    }
}

/// The six glass palettes. The glow sits at about a third of full strength, so the blur of
/// what is behind the window stays the main thing seen through the veil, and the veil is
/// thin for the same reason; `GlassContrastTests` holds the text colors to 4.5:1 on it.
public extension GlassPalette {
    private struct Surface { let veil: (UInt32, Double), sheen, grain: Double, sel: (UInt32, Double) }

    private static func makeGlow(
        _ orbs: [(UInt32, Double)], _ core: Double, _ orbHal: (UInt32, Double),
        _ spectrum: ([UInt32], Double), _ arcHal: (UInt32, Double)
    ) -> Glow {
        Glow(
            orbs: orbs.map { Orb(color: .init(hex: $0.0, alpha: $0.1)) }, orbCore: core,
            orbHalation: .init(hex: orbHal.0, alpha: orbHal.1),
            spectrum: spectrum.0.map { .init(hex: $0, alpha: spectrum.1) },
            arcHalation: .init(hex: arcHal.0, alpha: arcHal.1)
        )
    }

    private static func make(
        _ theme: GlassTheme, _ variant: Variant, _ glow: Glow?, _ surf: Surface, _ hex: [UInt32]
    ) -> GlassPalette {
        let isLight = variant == .light, cols = hex.map { GlassRGBA(hex: $0) }
        let bgHex: UInt32 = isLight ? 0xFFFFFF : surf.veil.0
        let txt = Text(
            text: cols[0], muted: cols[1], heading: cols[2], link: cols[3], code: cols[4],
            codeBackground: .init(hex: bgHex, alpha: isLight ? 0.55 : 0.24), frontmatter: cols[5],
            frontmatterBackground: .init(hex: bgHex, alpha: isLight ? 0.42 : 0.18), listMarker: cols[6],
            tsxKeyword: cols[7], tsxString: cols[8], tsxTag: cols[9], tsxAttribute: cols[10],
            tsxPunctuation: cols[11], selection: .init(hex: surf.sel.0, alpha: surf.sel.1), caret: cols[12]
        )
        return GlassPalette(
            theme: theme, variant: variant, blurLimit: isLight ? 0.75 : 0.28, glow: glow,
            veil: .init(hex: surf.veil.0, alpha: surf.veil.1), sheen: .init(hex: 0xFFFFFF, alpha: surf.sheen),
            grainOpacity: surf.grain, text: txt
        )
    }

    static let glacierLight = make(
        .glacier, .light, makeGlow(
            [(0xA9B8FF, 0.273), (0x8FD3F2, 0.231), (0x93DDD4, 0.175), (0xC3B8F5, 0.193)],
            0.12, (0xC4DCFF, 0.056), ([0x86E3EE, 0x7CC4FF, 0x8FA2FF, 0xB09CFF], 0.07), (0x9CC8FF, 0.042)
        ), Surface(veil: (0xFFFFFF, 0.26), sheen: 0.32, grain: 0.08, sel: (0x7FA6FF, 0.28)),
        [0x1A2030, 0x4D566A, 0x23408F, 0x0A5A8A, 0x3B3F9E, 0x0B5B63, 0x2C5792,
         0x3A3FA8, 0x0E5F5A, 0x1D43B5, 0x0A5E77, 0x4D566A, 0x2F5BD6]
    )

    static let glacierDark = make(
        .glacier, .dark, makeGlow(
            [(0x4E6CFF, 0.217), (0x1F9BD6, 0.175), (0x1DB3A3, 0.126), (0x7A6CF2, 0.161)],
            0.14, (0x5EA4FF, 0.042), ([0x4FD6E6, 0x4FA8FF, 0x6E80FF, 0x9A80FF], 0.091), (0x4F8EFF, 0.042)
        ), Surface(veil: (0x0E1424, 0.36), sheen: 0.06, grain: 0.09, sel: (0x5B7CF0, 0.30)),
        [0xE8EDF7, 0xC4CCE0, 0xCFDDFF, 0x93DCFF, 0xCCC6FF, 0x86E6EE, 0xB1CDFF,
         0xCEC5FF, 0x9CEFE0, 0xB0CEFF, 0x8AE9F5, 0xC4CCE0, 0xC9DAFF]
    )

    static let duskLight = make(
        .dusk, .light, makeGlow(
            [(0xFFB59A, 0.217), (0xF3A0B5, 0.196), (0xFFD18F, 0.203), (0xDDB3CF, 0.175)],
            0.12, (0xFF8A65, 0.049), ([0xFFD27A, 0xFFB27A, 0xFF928E, 0xE895B8], 0.07), (0xFF9466, 0.042)
        ), Surface(veil: (0xFFFBF7, 0.26), sheen: 0.30, grain: 0.09, sel: (0xFFA67E, 0.30)),
        [0x2A1E1C, 0x624F4A, 0x8A2E3B, 0x8F380D, 0x7A2E6E, 0x6B4A12, 0x8C3B16,
         0x9C1F4F, 0x62530F, 0x8A2E3B, 0x784819, 0x624F4A, 0xC2410C]
    )

    static let duskDark = make(
        .dusk, .dark, makeGlow(
            [(0xFF8C5E, 0.161), (0xE0587C, 0.147), (0xFFB54D, 0.119), (0xA65A8E, 0.14)],
            0.14, (0xFF5A36, 0.049), ([0xFFC45C, 0xFF9560, 0xFF6680, 0xD8649E], 0.091), (0xFF6A3D, 0.042)
        ), Surface(veil: (0x1A1113, 0.36), sheen: 0.06, grain: 0.09, sel: (0xE0705A, 0.30)),
        [0xF4EAE6, 0xDCCCC7, 0xFFD9C9, 0xFFC48A, 0xF9BFDA, 0xF2D59A, 0xFFC298,
         0xFFBDD3, 0xF2E0A0, 0xFFC8B8, 0xF5C79A, 0xDCCCC7, 0xFFD2BE]
    )

    static let frostedLight = make(
        .frosted, .light, nil, Surface(veil: (0xFFFFFF, 0.30), sheen: 0.30, grain: 0.08, sel: (0x9FB0CF, 0.32)),
        [0x1C1E23, 0x545862, 0x2B3445, 0x1F5A85, 0x5A3E66, 0x2F5550, 0x6A5440,
         0x6B3A5A, 0x2F5A3E, 0x2B4A8A, 0x2F5A6A, 0x545862, 0x3A4660]
    )

    static let frostedDark = make(
        .frosted, .dark, nil, Surface(veil: (0x101114, 0.42), sheen: 0.05, grain: 0.09, sel: (0x8E9AB8, 0.32)),
        [0xECEDF1, 0xC4C7D0, 0xE4E7EF, 0xA9C8F0, 0xE0C6E4, 0xA9DCCF, 0xDCCBB0,
         0xE5C3D6, 0xB8E0C8, 0xBCCDF2, 0xA9D6DF, 0xC4C7D0, 0xE4E7EF]
    )
}

/// Relative geometry and slow discrete keyframe motion shared by glowing glass themes.
public struct GlassMotion: Equatable, Sendable {
    public struct Orb: Equatable, Sendable {
        public var center: CGPoint, diameter: Double, drift: [CGVector], driftDuration: Double
        public var breathe: ClosedRange<Double>, breatheDuration: Double
    }

    /// The dispersed light: a soft spectral arc, part of a ring whose center lies outside
    /// the backdrop, inside a wider warm halation ring.
    public struct Arc: Equatable, Sendable {
        public var center: CGPoint, radius: Double, spectrum, halation: ClosedRange<Double>
        public var drift: [CGVector], driftDuration: Double, swell: ClosedRange<Double>, swellDuration: Double
        public var breathe: ClosedRange<Double>, breatheDuration: Double
    }

    public var orbs: [Orb], arc: Arc, minimumFrameRate, maximumFrameRate, preferredFrameRate: Float
}

public extension GlassMotion {
    private static func orb(
        _ pos: (Double, Double), _ diam: Double, _ drift: [(Double, Double)],
        _ timing: (Double, Double), _ breathe: ClosedRange<Double>
    ) -> Orb {
        Orb(
            center: CGPoint(x: pos.0, y: pos.1), diameter: diam,
            drift: [.zero] + drift.map { CGVector(dx: $0.0, dy: $0.1) },
            driftDuration: timing.0, breathe: breathe, breatheDuration: timing.1
        )
    }

    static let standard = GlassMotion(
        orbs: [
            orb((0.16, 0.18), 1.00, [(0.07, -0.05), (0.03, 0.06), (-0.05, 0.02)], (31, 11.5), 0.80 ... 1),
            orb((0.88, 0.26), 0.86, [(-0.06, 0.05), (-0.02, -0.05), (0.05, 0.02)], (37, 14.5), 0.75 ... 1),
            orb((0.72, 0.92), 0.92, [(0.05, -0.07), (-0.06, -0.02), (0.02, 0.05)], (41, 15.5), 0.78 ... 1),
            orb((0.06, 0.94), 0.74, [(0.07, 0.02), (0.02, -0.06), (-0.04, -0.02)], (27, 9.5), 0.72 ... 1),
        ],
        arc: Arc(
            center: CGPoint(x: -0.12, y: -0.36), radius: 1.05, spectrum: 0.58 ... 0.95, halation: 0.5 ... 1,
            drift: [.zero, CGVector(dx: 0.025, dy: -0.02), CGVector(dx: -0.015, dy: 0.025)],
            driftDuration: 33, swell: 0.97 ... 1.03, swellDuration: 23.5, breathe: 0.7 ... 1, breatheDuration: 18.5
        ),
        minimumFrameRate: 6, maximumFrameRate: 12, preferredFrameRate: 10
    )
}

extension GlassMotion {
    struct LightAnimations { let drift, breathe: CAKeyframeAnimation, swell: CAKeyframeAnimation? }

    func lightAnimations() -> [LightAnimations] {
        let ring = LightAnimations(
            drift: drift(arc.drift.map(anchor), duration: arc.driftDuration),
            breathe: breathe(arc.breathe, duration: arc.breatheDuration),
            swell: swell(arc.swell, duration: arc.swellDuration)
        )
        return orbs.map {
            LightAnimations(
                drift: drift($0.drift.map(anchor), duration: $0.driftDuration),
                breathe: breathe($0.breathe, duration: $0.breatheDuration), swell: nil
            )
        } + [ring, ring]
    }

    /// A drift offset (top-leading, y down) as an anchor point in the unflipped layer.
    func anchor(_ offset: CGVector) -> CGPoint {
        CGPoint(x: 0.5 + offset.dx, y: 0.5 - offset.dy)
    }

    func drift(_ anchors: [CGPoint], duration: Double) -> CAKeyframeAnimation {
        let pts = anchors.map { SIMD2(Double($0.x), Double($0.y)) }
        return animation("anchorPoint", duration: duration) { prog in
            guard pts.count > 1 else {
                let first = pts.first ?? SIMD2(repeating: 0.5)
                return NSValue(point: CGPoint(x: first.x, y: first.y))
            }
            let pos = prog * Double(pts.count - 1), idx = min(Int(pos), pts.count - 2), frac = pos - Double(idx)
            let start = pts[idx], end = pts[idx + 1], comp = 1 - frac
            let tan0 = idx == 0 ? end - start : (end - pts[idx - 1]) / 2
            let tan1 = idx + 2 == pts.count ? end - start : (pts[idx + 2] - start) / 2
            let hermite = (tan0 * comp - tan1 * frac) * (frac * comp)
            let pt = start + (end - start) * (frac * frac * (3 - 2 * frac)) + hermite
            return NSValue(point: CGPoint(x: pt.x, y: pt.y))
        }
    }

    func breathe(_ range: ClosedRange<Double>, duration: Double) -> CAKeyframeAnimation {
        scalar("opacity", from: range.upperBound, to: range.lowerBound, duration: duration)
    }

    func swell(_ range: ClosedRange<Double>, duration: Double) -> CAKeyframeAnimation {
        scalar("transform.scale", from: range.lowerBound, to: range.upperBound, duration: duration)
    }

    private func scalar(_ keyPath: String, from: Double, to: Double, duration: Double) -> CAKeyframeAnimation {
        animation(keyPath, duration: duration) { NSNumber(value: from + $0 * (to - from)) }
    }

    private func animation(_ keyPath: String, duration: Double, value: (Double) -> NSValue) -> CAKeyframeAnimation {
        let count = max(1, Int((duration * Double(preferredFrameRate)).rounded()))
        let times = (0 ... count).map { Double($0) / Double(count) }, anim = CAKeyframeAnimation(keyPath: keyPath)
        anim.calculationMode = .discrete
        anim.keyTimes = times.map { NSNumber(value: $0) }
        anim.values = times.dropLast().map { value(UnitCurve.easeInOut.value(at: $0)) }
        anim.timingFunction = CAMediaTimingFunction(name: .linear)
        anim.duration = duration
        anim.autoreverses = true
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        let lo = minimumFrameRate, hi = maximumFrameRate, pref = preferredFrameRate
        anim.preferredFrameRateRange = CAFrameRateRange(minimum: lo, maximum: hi, preferred: pref)
        return anim
    }
}
