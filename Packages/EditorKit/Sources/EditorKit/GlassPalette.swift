import Foundation

/// The glass editor themes (project-reference.md §11): frosted glass over a blur of what is behind the
/// window. Glacier and Dusk add slowly drifting colored light under the glass.
public enum GlassTheme: String, CaseIterable, Sendable {
    /// Cool blue and teal light.
    case glacier
    /// Warm peach and rose light.
    case dusk
    /// No light of its own: the blur of what is behind the window, the veil and the grain.
    case frosted
}

/// Colors of one glass theme for one appearance: the light under the glass, the glass
/// itself, and the editor's text colors on it.
///
/// The backdrop is drawn bottom to top: the system material blurring what is behind the
/// window, the blur limit, the glow (light orbs, each with a halation fringe, and a spectral
/// arc inside its own halation), the frosted veil, the sheen, and the film grain. Text is
/// drawn on the veil. What the material shows depends on what is behind the window, so
/// `GlassContrastTests` assumes it may be anything the blur limit lets through, black to the
/// limit (dark) or the limit to white (light). It renders the glow, veil and sheen over both
/// ends in every drift pose and window shape, and holds each text color to 4.5:1 against
/// the brightest (dark) or darkest (light) pixel under the grain averaged over its tile,
/// and to 3:1 under the single strongest speck.
public struct GlassPalette: Equatable, Sendable {
    public enum Variant: Equatable, Sendable {
        case light
        case dark
    }

    public struct Orb: Equatable, Sendable {
        public var color: GlassRGBA
    }

    /// Colored light drifting under the glass.
    public struct Glow: Equatable, Sendable {
        /// Four orbs; `GlassMotion.orbs` places and moves them.
        public var orbs: [Orb]
        /// White mixed into each orb's center, so the light blooms from a brighter core.
        public var orbCore: Double
        /// Fringe at each orb's edge, the color film halation leaves around bright light.
        public var orbHalation: GlassRGBA
        /// Dispersed spectrum across the arc, innermost first.
        public var spectrum: [GlassRGBA]
        /// Wide glow around the arc.
        public var arcHalation: GlassRGBA
    }

    public struct Text: Equatable, Sendable {
        public var text: GlassRGBA
        public var muted: GlassRGBA
        public var heading: GlassRGBA
        public var link: GlassRGBA
        public var code: GlassRGBA
        public var codeBackground: GlassRGBA
        public var frontmatter: GlassRGBA
        public var frontmatterBackground: GlassRGBA
        public var listMarker: GlassRGBA
        public var tsxKeyword: GlassRGBA
        public var tsxString: GlassRGBA
        public var tsxTag: GlassRGBA
        public var tsxAttribute: GlassRGBA
        public var tsxPunctuation: GlassRGBA
        public var selection: GlassRGBA
        public var caret: GlassRGBA

        /// Foreground slots that must stay readable on the glass, with their names for test output.
        public var readableForegrounds: [(name: String, color: GlassRGBA)] {
            [
                ("text", text), ("muted", muted), ("heading", heading), ("link", link),
                ("code", code), ("frontmatter", frontmatter), ("listMarker", listMarker),
                ("tsxKeyword", tsxKeyword), ("tsxString", tsxString), ("tsxTag", tsxTag),
                ("tsxAttribute", tsxAttribute), ("tsxPunctuation", tsxPunctuation),
            ]
        }
    }

    public var theme: GlassTheme
    public var variant: Variant
    /// The darkest (light glass) or brightest (dark glass) gray the blur of what is behind the
    /// window may show. Content past it is clipped to it, so the text keeps its contrast over
    /// any window or wallpaper; content within it shows through unchanged.
    public var blurLimit: Double
    /// The light under the glass; nil for a theme that shows only the blur behind it.
    public var glow: Glow?
    /// The frosted glass over the blur and the light. Its alpha sets how much shows through.
    public var veil: GlassRGBA
    /// Light caught by the top-leading corner of the glass.
    public var sheen: GlassRGBA
    /// Opacity of the grain layer; the tile's own alpha is at most `GlassGrain.peakAlpha`.
    public var grainOpacity: Double
    public var text: Text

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
