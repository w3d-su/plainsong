import CoreGraphics
import Foundation

/// An sRGB color with straight (not premultiplied) alpha. Plain values, so the Prism Glass
/// palettes are `Sendable` and their contrast can be checked without resolving `NSColor`s.
public struct PrismGlassRGBA: Equatable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    /// `0xRRGGBB` with a separate alpha.
    public init(hex: UInt32, alpha: Double = 1) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            alpha: alpha
        )
    }

    public func withAlpha(_ alpha: Double) -> PrismGlassRGBA {
        PrismGlassRGBA(red: red, green: green, blue: blue, alpha: alpha)
    }

    public var cgColor: CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    /// Source-over in gamma-encoded sRGB, which is how the window server blends the layers.
    public func composited(over background: PrismGlassRGBA) -> PrismGlassRGBA {
        let outAlpha = alpha + background.alpha * (1 - alpha)
        guard outAlpha > 0 else { return PrismGlassRGBA(red: 0, green: 0, blue: 0, alpha: 0) }
        func channel(_ top: Double, _ bottom: Double) -> Double {
            (top * alpha + bottom * background.alpha * (1 - alpha)) / outAlpha
        }
        return PrismGlassRGBA(
            red: channel(red, background.red),
            green: channel(green, background.green),
            blue: channel(blue, background.blue),
            alpha: outAlpha
        )
    }

    /// WCAG 2.x relative luminance of the opaque color.
    public var relativeLuminance: Double {
        func linear(_ value: Double) -> Double {
            value <= 0.040_45 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG contrast ratio of two opaque colors, 1...21.
    public static func contrastRatio(_ first: PrismGlassRGBA, _ second: PrismGlassRGBA) -> Double {
        let lighter = max(first.relativeLuminance, second.relativeLuminance)
        let darker = min(first.relativeLuminance, second.relativeLuminance)
        return (lighter + 0.05) / (darker + 0.05)
    }
}

/// Colors of the Prism Glass theme for one appearance: the light behind the glass, the
/// glass itself, and the editor's text colors on it.
///
/// The backdrop is painted bottom to top: the base gradient, the light orbs (each with a
/// warm halation fringe), the spectral arc inside its halation glow, the frosted veil, the
/// sheen, and the film grain. Text is drawn on the veil. `PrismGlassContrastTests` renders
/// the backdrop in every drift pose and window shape and holds each text color to 4.5:1
/// against the brightest (dark) or darkest (light) pixel, which is why the dark veil is
/// heavier than the light one: bright light under dark glass is what costs contrast.
public struct PrismGlassPalette: Equatable, Sendable {
    public enum Variant: Equatable, Sendable {
        case light
        case dark
    }

    public struct Orb: Equatable, Sendable {
        public var color: PrismGlassRGBA
    }

    public struct Text: Equatable, Sendable {
        public var text: PrismGlassRGBA
        public var muted: PrismGlassRGBA
        public var heading: PrismGlassRGBA
        public var link: PrismGlassRGBA
        public var code: PrismGlassRGBA
        public var codeBackground: PrismGlassRGBA
        public var frontmatter: PrismGlassRGBA
        public var frontmatterBackground: PrismGlassRGBA
        public var listMarker: PrismGlassRGBA
        public var tsxKeyword: PrismGlassRGBA
        public var tsxString: PrismGlassRGBA
        public var tsxTag: PrismGlassRGBA
        public var tsxAttribute: PrismGlassRGBA
        public var tsxPunctuation: PrismGlassRGBA
        public var selection: PrismGlassRGBA
        public var caret: PrismGlassRGBA

        /// Foreground slots that must stay readable on the glass, with their names for test output.
        public var readableForegrounds: [(name: String, color: PrismGlassRGBA)] {
            [
                ("text", text), ("muted", muted), ("heading", heading), ("link", link),
                ("code", code), ("frontmatter", frontmatter), ("listMarker", listMarker),
                ("tsxKeyword", tsxKeyword), ("tsxString", tsxString), ("tsxTag", tsxTag),
                ("tsxAttribute", tsxAttribute), ("tsxPunctuation", tsxPunctuation),
            ]
        }
    }

    public var variant: Variant
    public var baseTop: PrismGlassRGBA
    public var baseBottom: PrismGlassRGBA
    /// Four orbs; `PrismGlassMotion.orbs` places and moves them.
    public var orbs: [Orb]
    /// White mixed into each orb's center, so the light blooms from a brighter core.
    public var orbCore: Double
    /// Warm fringe at each orb's edge, the color film halation leaves around bright light.
    public var orbHalation: PrismGlassRGBA
    /// Dispersed spectrum across the arc, red edge innermost.
    public var spectrum: [PrismGlassRGBA]
    /// Wide warm glow around the arc.
    public var arcHalation: PrismGlassRGBA
    /// The frosted glass over the light. Its alpha sets how much light shows through.
    public var veil: PrismGlassRGBA
    /// Light caught by the top-leading corner of the glass.
    public var sheen: PrismGlassRGBA
    /// Opacity of the grain layer; the tile's own alpha is at most `PrismGlassGrain.peakAlpha`.
    public var grainOpacity: Double
    public var text: Text

    public static func palette(for variant: Variant) -> PrismGlassPalette {
        switch variant {
        case .light: light
        case .dark: dark
        }
    }
}

public extension PrismGlassPalette {
    static let dark = PrismGlassPalette(
        variant: .dark,
        baseTop: PrismGlassRGBA(hex: 0x0D0E1C),
        baseBottom: PrismGlassRGBA(hex: 0x150F29),
        orbs: [
            Orb(color: PrismGlassRGBA(hex: 0x7C5CFF, alpha: 0.70)),
            Orb(color: PrismGlassRGBA(hex: 0x2A9FE0, alpha: 0.50)),
            Orb(color: PrismGlassRGBA(hex: 0xF2559E, alpha: 0.42)),
            Orb(color: PrismGlassRGBA(hex: 0xFF9F43, alpha: 0.34)),
        ],
        orbCore: 0.14,
        orbHalation: PrismGlassRGBA(hex: 0xFF5A36, alpha: 0.14),
        spectrum: [0xFF4D6D, 0xFF9A3C, 0xFFE45C, 0x5CFF9D, 0x4DD8FF, 0x6E7BFF, 0xB45CFF].map {
            PrismGlassRGBA(hex: $0, alpha: 0.26)
        },
        arcHalation: PrismGlassRGBA(hex: 0xFF6A3D, alpha: 0.12),
        veil: PrismGlassRGBA(hex: 0x111324, alpha: 0.58),
        sheen: PrismGlassRGBA(hex: 0xFFFFFF, alpha: 0.06),
        grainOpacity: 0.09,
        text: Text(
            text: PrismGlassRGBA(hex: 0xECEAF6),
            muted: PrismGlassRGBA(hex: 0xC3C0DD),
            heading: PrismGlassRGBA(hex: 0xE2D8FF),
            link: PrismGlassRGBA(hex: 0x93DCFF),
            code: PrismGlassRGBA(hex: 0xF9BEF4),
            codeBackground: PrismGlassRGBA(hex: 0xFFFFFF, alpha: 0.045),
            frontmatter: PrismGlassRGBA(hex: 0x86EEDC),
            frontmatterBackground: PrismGlassRGBA(hex: 0xFFFFFF, alpha: 0.035),
            listMarker: PrismGlassRGBA(hex: 0xFFC685),
            tsxKeyword: PrismGlassRGBA(hex: 0xFFADD5),
            tsxString: PrismGlassRGBA(hex: 0x9CF3BE),
            tsxTag: PrismGlassRGBA(hex: 0xA9C9FF),
            tsxAttribute: PrismGlassRGBA(hex: 0x8AE9F5),
            tsxPunctuation: PrismGlassRGBA(hex: 0xC3C0DD),
            selection: PrismGlassRGBA(hex: 0x8A6CF0, alpha: 0.30),
            caret: PrismGlassRGBA(hex: 0xF3D2FF)
        )
    )

    static let light = PrismGlassPalette(
        variant: .light,
        baseTop: PrismGlassRGBA(hex: 0xF6F3FB),
        baseBottom: PrismGlassRGBA(hex: 0xEDF1F9),
        orbs: [
            Orb(color: PrismGlassRGBA(hex: 0xB9A6FF, alpha: 0.80)),
            Orb(color: PrismGlassRGBA(hex: 0x7CCBF5, alpha: 0.66)),
            Orb(color: PrismGlassRGBA(hex: 0xFF9CCB, alpha: 0.60)),
            Orb(color: PrismGlassRGBA(hex: 0xFFC47E, alpha: 0.62)),
        ],
        orbCore: 0.12,
        orbHalation: PrismGlassRGBA(hex: 0xFF8A65, alpha: 0.14),
        spectrum: [0xFF6B81, 0xFFB15C, 0xFFE873, 0x73F2AE, 0x62D9FF, 0x7F8CFF, 0xC07BFF].map {
            PrismGlassRGBA(hex: $0, alpha: 0.2)
        },
        arcHalation: PrismGlassRGBA(hex: 0xFF8A5C, alpha: 0.12),
        veil: PrismGlassRGBA(hex: 0xFFFFFF, alpha: 0.44),
        sheen: PrismGlassRGBA(hex: 0xFFFFFF, alpha: 0.32),
        grainOpacity: 0.08,
        text: Text(
            text: PrismGlassRGBA(hex: 0x1E1B2E),
            muted: PrismGlassRGBA(hex: 0x57536E),
            heading: PrismGlassRGBA(hex: 0x4527A0),
            link: PrismGlassRGBA(hex: 0x09548F),
            code: PrismGlassRGBA(hex: 0x8E1B95),
            codeBackground: PrismGlassRGBA(hex: 0xFFFFFF, alpha: 0.55),
            frontmatter: PrismGlassRGBA(hex: 0x0A5C54),
            frontmatterBackground: PrismGlassRGBA(hex: 0xFFFFFF, alpha: 0.42),
            listMarker: PrismGlassRGBA(hex: 0x8F3A0C),
            tsxKeyword: PrismGlassRGBA(hex: 0xA3165A),
            tsxString: PrismGlassRGBA(hex: 0x105F30),
            tsxTag: PrismGlassRGBA(hex: 0x1D43B5),
            tsxAttribute: PrismGlassRGBA(hex: 0x0A6079),
            tsxPunctuation: PrismGlassRGBA(hex: 0x57536E),
            selection: PrismGlassRGBA(hex: 0x8B6BFF, alpha: 0.26),
            caret: PrismGlassRGBA(hex: 0x6D3BEA)
        )
    )
}
