import AppKit
import SwiftUI

/// WCAG-verified frosted-glass and ASCII telemetry palette for the ASCII Frost theme family.
///
/// Adapts cleanly to Light ("Glacial Frost Blueprint") and Dark ("Obsidian Ice Terminal")
/// appearances, as well as macOS Reduce Transparency and Increase Contrast accessibility settings.
struct ASCIIFrostPalette: Equatable, Sendable {
    let isDark: Bool
    let reduceTransparency: Bool
    let increaseContrast: Bool

    let backdropBase: Color
    let backdropBottomTint: Color
    let ambientAuroraPrimary: Color
    let ambientAuroraSecondary: Color
    let ambientAuroraTertiary: Color
    let asciiGlyphMuted: Color
    let asciiGlyphCrest: Color
    let asciiGridTick: Color

    let paneSurface: Color
    let editorSurface: Color
    let gutterSurface: Color
    let chromeBarSurface: Color
    let cardSurface: Color
    let controlSurface: Color
    let hoverFill: Color

    let glassBorderEdge: Color
    let glassSpecularTop: Color
    let glassBorderBottom: Color
    let divider: Color
    let asciiCornerInk: Color

    let accentPrimary: Color
    let accentGlow: Color
    let accentSecondary: Color
    let telemetryAmber: Color
    let telemetryCritical: Color

    let primaryText: Color
    let secondaryText: Color
    let mutedText: Color

    let glyphMutedMinAlpha: Double
    let glyphMutedMaxAlpha: Double
    let glyphCrestMinAlpha: Double
    let glyphCrestMaxAlpha: Double

    static func resolve(
        colorScheme: ColorScheme,
        reduceTransparency: Bool = false,
        increaseContrast: Bool = false
    ) -> ASCIIFrostPalette {
        if colorScheme == .dark {
            dark(reduceTransparency: reduceTransparency, increaseContrast: increaseContrast)
        } else {
            light(reduceTransparency: reduceTransparency, increaseContrast: increaseContrast)
        }
    }

    static func dark(
        reduceTransparency: Bool = false,
        increaseContrast: Bool = false
    ) -> ASCIIFrostPalette {
        ASCIIFrostPalette(
            isDark: true,
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast,
            backdropBase: Color(hexRGB: 0x070C12, opacity: reduceTransparency ? 1.0 : 0.78),
            backdropBottomTint: Color(hexRGB: 0x050910, opacity: reduceTransparency ? 1.0 : 0.88),
            ambientAuroraPrimary: Color(hexRGB: 0x0D9488, opacity: reduceTransparency ? 0.12 : 0.22),
            ambientAuroraSecondary: Color(hexRGB: 0x38BDF8, opacity: reduceTransparency ? 0.10 : 0.16),
            ambientAuroraTertiary: Color(hexRGB: 0x6366F1, opacity: reduceTransparency ? 0.06 : 0.10),
            asciiGlyphMuted: Color(hexRGB: 0x94B8C8),
            asciiGlyphCrest: Color(hexRGB: 0x5EEAD4),
            asciiGridTick: Color(hexRGB: 0x7DD3FC, opacity: increaseContrast ? 0.18 : 0.09),
            paneSurface: Color(hexRGB: 0x0D1520, opacity: reduceTransparency ? 0.98 : 0.56),
            editorSurface: Color(hexRGB: 0x0B1118, opacity: reduceTransparency ? 0.99 : 0.80),
            gutterSurface: Color(hexRGB: 0x090F16, opacity: reduceTransparency ? 0.98 : 0.72),
            chromeBarSurface: Color(hexRGB: 0x0E1722, opacity: reduceTransparency ? 0.98 : 0.68),
            cardSurface: Color(hexRGB: 0x0F1A26, opacity: reduceTransparency ? 0.98 : 0.64),
            controlSurface: Color(hexRGB: 0x132231, opacity: reduceTransparency ? 0.96 : 0.56),
            hoverFill: Color(hexRGB: 0x5EEAD4, opacity: increaseContrast ? 0.22 : 0.12),
            glassBorderEdge: Color(hexRGB: 0xBAE6FD, opacity: increaseContrast ? 0.42 : 0.18),
            glassSpecularTop: Color(hexRGB: 0xE0F2FE, opacity: increaseContrast ? 0.58 : 0.30),
            glassBorderBottom: Color(hexRGB: 0x5EEAD4, opacity: increaseContrast ? 0.40 : 0.15),
            divider: Color(hexRGB: 0xBAE6FD, opacity: increaseContrast ? 0.38 : 0.15),
            asciiCornerInk: Color(hexRGB: 0x5EEAD4, opacity: increaseContrast ? 0.78 : 0.52),
            accentPrimary: Color(hexRGB: 0x5EEAD4),
            accentGlow: Color(hexRGB: 0x5EEAD4, opacity: increaseContrast ? 0.32 : 0.22),
            accentSecondary: Color(hexRGB: 0x7DD3FC),
            telemetryAmber: Color(hexRGB: 0xFCD34D),
            telemetryCritical: Color(hexRGB: 0xFB7185),
            primaryText: Color(hexRGB: 0xE6F1F5),
            secondaryText: Color(hexRGB: 0x94B0C2),
            mutedText: Color(hexRGB: 0x6D899D),
            glyphMutedMinAlpha: increaseContrast ? 0.14 : 0.10,
            glyphMutedMaxAlpha: increaseContrast ? 0.28 : 0.22,
            glyphCrestMinAlpha: increaseContrast ? 0.34 : 0.26,
            glyphCrestMaxAlpha: increaseContrast ? 0.52 : 0.40
        )
    }

    static func light(
        reduceTransparency: Bool = false,
        increaseContrast: Bool = false
    ) -> ASCIIFrostPalette {
        ASCIIFrostPalette(
            isDark: false,
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast,
            backdropBase: Color(hexRGB: 0xEEF7FB, opacity: reduceTransparency ? 1.0 : 0.90),
            backdropBottomTint: Color(hexRGB: 0xE4F2F8, opacity: reduceTransparency ? 1.0 : 0.94),
            ambientAuroraPrimary: Color(hexRGB: 0x2DD4BF, opacity: reduceTransparency ? 0.14 : 0.22),
            ambientAuroraSecondary: Color(hexRGB: 0x60A5FA, opacity: reduceTransparency ? 0.12 : 0.20),
            ambientAuroraTertiary: Color(hexRGB: 0x67E8F9, opacity: reduceTransparency ? 0.10 : 0.18),
            asciiGlyphMuted: Color(hexRGB: 0x2C4A5E),
            asciiGlyphCrest: Color(hexRGB: 0x0F766E),
            asciiGridTick: Color(hexRGB: 0x0F766E, opacity: increaseContrast ? 0.20 : 0.11),
            paneSurface: Color(hexRGB: 0xF6FBFE, opacity: reduceTransparency ? 0.98 : 0.72),
            editorSurface: Color(hexRGB: 0xF7FBFE, opacity: reduceTransparency ? 0.99 : 0.86),
            gutterSurface: Color(hexRGB: 0xEEF6FA, opacity: reduceTransparency ? 0.98 : 0.80),
            chromeBarSurface: Color(hexRGB: 0xF3F9FD, opacity: reduceTransparency ? 0.98 : 0.80),
            cardSurface: Color(hexRGB: 0xFAFDFF, opacity: reduceTransparency ? 0.98 : 0.82),
            controlSurface: Color(hexRGB: 0xE5F2F8, opacity: reduceTransparency ? 0.96 : 0.72),
            hoverFill: Color(hexRGB: 0x0F766E, opacity: increaseContrast ? 0.18 : 0.10),
            glassBorderEdge: Color(hexRGB: 0x0F172A, opacity: increaseContrast ? 0.40 : 0.13),
            glassSpecularTop: Color(hexRGB: 0xFFFFFF, opacity: increaseContrast ? 0.96 : 0.88),
            glassBorderBottom: Color(hexRGB: 0x0F766E, opacity: increaseContrast ? 0.42 : 0.18),
            divider: Color(hexRGB: 0x0F172A, opacity: increaseContrast ? 0.38 : 0.12),
            asciiCornerInk: Color(hexRGB: 0x0F766E, opacity: increaseContrast ? 0.72 : 0.50),
            accentPrimary: Color(hexRGB: 0x0F766E),
            accentGlow: Color(hexRGB: 0x0F766E, opacity: increaseContrast ? 0.24 : 0.16),
            accentSecondary: Color(hexRGB: 0x0369A1),
            telemetryAmber: Color(hexRGB: 0xB45309),
            telemetryCritical: Color(hexRGB: 0xBE123C),
            primaryText: Color(hexRGB: 0x0F172A),
            secondaryText: Color(hexRGB: 0x3B5266),
            mutedText: Color(hexRGB: 0x5E768A),
            glyphMutedMinAlpha: increaseContrast ? 0.15 : 0.11,
            glyphMutedMaxAlpha: increaseContrast ? 0.26 : 0.21,
            glyphCrestMinAlpha: increaseContrast ? 0.32 : 0.25,
            glyphCrestMaxAlpha: increaseContrast ? 0.48 : 0.38
        )
    }

    var effectiveMaterial: Material {
        .ultraThinMaterial
    }

    var borderGradient: LinearGradient {
        LinearGradient(
            colors: [glassSpecularTop, glassBorderEdge, glassBorderBottom],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

extension Color {
    init(hexRGB: UInt32, opacity: Double = 1.0) {
        let red = Double((hexRGB >> 16) & 0xFF) / 255.0
        let green = Double((hexRGB >> 8) & 0xFF) / 255.0
        let blue = Double(hexRGB & 0xFF) / 255.0
        self.init(.sRGB, red: red, green: green, blue: blue, opacity: opacity)
    }
}
