import AppKit

/// One appearance's colors for the ASCII Glass window artwork. Dark is smoked glass lit
/// by phosphor mint, cyan and magenta; light is frosted white inked in deep teal. Alphas
/// are low on purpose: the glyphs move behind the editor's text, and a writing tool stays
/// calm (the motion reads as shimmer, not noise).
struct ASCIIGlassPalette {
    /// Mood wash painted over the frosted desktop, top-left to bottom-right.
    let tint: [NSColor]
    /// The drifting lights inside the glass: mint, cyan, magenta.
    let aurora: [NSColor]
    /// Glyph color at the field's left edge, shading toward `glyphEnd` at the right edge.
    let glyphStart: NSColor
    let glyphEnd: NSColor
    /// How much further the rows dim toward the bottom (green channel loss over the field).
    let glyphRowDimming: Float
    /// The resting field's opacity; ripples brighten individual cells above this.
    let fieldOpacity: Float
    /// The slow CRT scan beam's glow.
    let beam: NSColor
    /// Diagonal glass sheen strength.
    let sheenAlpha: CGFloat

    init(dark: Bool) {
        if dark {
            tint = [
                Self.rgb(0x061A16, 0.52),
                Self.rgb(0x081324, 0.42),
                Self.rgb(0x170F2E, 0.52),
            ]
            aurora = [
                Self.rgb(0x2EF2B0, 0.24),
                Self.rgb(0x4E8CFF, 0.20),
                Self.rgb(0xF45FD6, 0.15),
            ]
            glyphStart = Self.rgb(0x64F2B4, 1)
            glyphEnd = Self.rgb(0x9E8CFF, 1)
            glyphRowDimming = 0.22
            fieldOpacity = 0.34
            beam = Self.rgb(0x9FFFD9, 0.055)
            sheenAlpha = 0.05
        } else {
            tint = [
                Self.rgb(0xE4FBF1, 0.42),
                Self.rgb(0xEEF3FF, 0.30),
                Self.rgb(0xF1E9FF, 0.42),
            ]
            aurora = [
                Self.rgb(0x00C88F, 0.16),
                Self.rgb(0x3E78FF, 0.13),
                Self.rgb(0xE15CC0, 0.10),
            ]
            glyphStart = Self.rgb(0x00785A, 1)
            glyphEnd = Self.rgb(0x5B3BC8, 1)
            glyphRowDimming = 0.18
            fieldOpacity = 0.38
            beam = Self.rgb(0xFFFFFF, 0.28)
            sheenAlpha = 0.16
        }
    }

    static func rgb(_ value: UInt32, _ alpha: CGFloat) -> NSColor {
        NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: alpha
        )
    }
}
