import AppKit

/// Colors for one appearance. Dark is smoked glass with phosphor glyphs; light is frosted
/// white with ink-teal glyphs.
struct ASCIIGlassPalette {
    let tint: [NSColor]
    let aurora: [NSColor]
    let glyphStart: NSColor
    let glyphEnd: NSColor
    let fieldOpacity: Float
    let scanline: NSColor
    let beam: NSColor
    let sheenAlpha: CGFloat

    init(dark: Bool) {
        if dark {
            tint = [Self.rgb(0x08212B, 0.62), Self.rgb(0x0D1624, 0.5), Self.rgb(0x1E0F33, 0.6)]
            aurora = [Self.rgb(0x2EF2B5, 0.26), Self.rgb(0x4D7CFF, 0.22), Self.rgb(0xFF4FD8, 0.16)]
            glyphStart = Self.rgb(0x7DFFC7, 1)
            glyphEnd = Self.rgb(0xB59CFF, 1)
            fieldOpacity = 0.2
            scanline = Self.rgb(0x000000, 0.14)
            beam = Self.rgb(0x7DFFC7, 0.06)
            sheenAlpha = 0.05
        } else {
            tint = [Self.rgb(0xE6FFF5, 0.5), Self.rgb(0xF4F8FF, 0.35), Self.rgb(0xF2E9FF, 0.5)]
            aurora = [Self.rgb(0x00D49A, 0.18), Self.rgb(0x3D7BFF, 0.15), Self.rgb(0xFF5BC8, 0.11)]
            glyphStart = Self.rgb(0x00805E, 1)
            glyphEnd = Self.rgb(0x5B3FC4, 1)
            fieldOpacity = 0.24
            scanline = Self.rgb(0x000000, 0.035)
            beam = Self.rgb(0xFFFFFF, 0.3)
            sheenAlpha = 0.18
        }
    }

    private static func rgb(_ value: UInt32, _ alpha: CGFloat) -> NSColor {
        NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: alpha
        )
    }
}
