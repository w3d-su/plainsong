import AppKit
import SwiftUI

/// The shared visual vocabulary for ASCII Frost. The native backdrop and the
/// SwiftUI theme cards intentionally read the same values so the preview in
/// Settings cannot drift away from the real window.
enum ASCIIFrostPalette {
    static let glyphs = Array("·+/-\\|:=~0123456789<>[]{}*.")

    static let wordmark = "{ ASCII FROST }"
    static let caption = "// CRYSTALLINE INTERFACE :: 0x2D"

    static func colors(for appearance: NSAppearance, opaqueBase: Bool) -> ASCIIFrostColors {
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return ASCIIFrostColors(isDark: isDark, opaqueBase: opaqueBase)
    }

    static let cardAccent = Color(nsColor: NSColor(srgbRed: 0.22, green: 0.84, blue: 0.92, alpha: 1))
}

struct ASCIIFrostColors {
    let isDark: Bool
    let opaqueBase: Bool

    let baseTop: CGColor
    let baseBottom: CGColor
    let glyph: CGColor
    let glyphDim: CGColor
    let auroraTeal: CGColor
    let auroraBlue: CGColor
    let auroraMint: CGColor
    let ink: CGColor
    let inkMuted: CGColor
    let scrim: CGColor
    let shimmer: CGColor
    let vignette: CGColor

    init(isDark: Bool, opaqueBase: Bool) {
        self.isDark = isDark
        self.opaqueBase = opaqueBase

        if isDark {
            baseTop = Self.color(0.02, 0.11, 0.15, opaqueBase ? 1 : 0.78)
            baseBottom = Self.color(0.02, 0.20, 0.26, opaqueBase ? 1 : 0.70)
            glyph = Self.color(0.55, 0.92, 1.00, 0.34)
            glyphDim = Self.color(0.34, 0.78, 0.90, 0.20)
            auroraTeal = Self.color(0.12, 0.82, 0.92, 0.24)
            auroraBlue = Self.color(0.25, 0.42, 1.00, 0.20)
            auroraMint = Self.color(0.44, 1.00, 0.80, 0.13)
            ink = Self.color(0.90, 0.98, 1.00, 1)
            inkMuted = Self.color(0.58, 0.78, 0.84, 1)
            scrim = Self.color(0.00, 0.03, 0.05, 0.12)
            shimmer = Self.color(0.74, 0.98, 1.00, 0.13)
            vignette = Self.color(0.00, 0.04, 0.06, 0.28)
        } else {
            baseTop = Self.color(0.91, 0.98, 1.00, opaqueBase ? 1 : 0.76)
            baseBottom = Self.color(0.70, 0.91, 0.97, opaqueBase ? 1 : 0.66)
            glyph = Self.color(0.04, 0.43, 0.56, 0.30)
            glyphDim = Self.color(0.12, 0.56, 0.68, 0.17)
            auroraTeal = Self.color(0.16, 0.78, 0.92, 0.20)
            auroraBlue = Self.color(0.40, 0.57, 1.00, 0.15)
            auroraMint = Self.color(0.42, 0.96, 0.83, 0.14)
            ink = Self.color(0.03, 0.19, 0.25, 1)
            inkMuted = Self.color(0.22, 0.39, 0.45, 1)
            scrim = Self.color(1.00, 1.00, 1.00, 0.10)
            shimmer = Self.color(1.00, 1.00, 1.00, 0.26)
            vignette = Self.color(0.02, 0.28, 0.36, 0.16)
        }
    }

    private static func color(
        _ red: CGFloat,
        _ green: CGFloat,
        _ blue: CGFloat,
        _ alpha: CGFloat
    ) -> CGColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha).cgColor
    }
}

/// Pure motion policy, kept testable without creating a window or reading the
/// accessibility server. A static composition is still shown in every veto case.
struct ASCIIFrostMotionPolicy: Equatable {
    var userEnabled: Bool
    var reduceMotion: Bool
    var reduceTransparency: Bool
    var increaseContrast: Bool
    var lowPowerMode: Bool
    var applicationActive: Bool
    var windowVisible: Bool

    init(
        userEnabled: Bool,
        reduceMotion: Bool = false,
        reduceTransparency: Bool = false,
        increaseContrast: Bool = false,
        lowPowerMode: Bool = false,
        applicationActive: Bool = true,
        windowVisible: Bool = true
    ) {
        self.userEnabled = userEnabled
        self.reduceMotion = reduceMotion
        self.reduceTransparency = reduceTransparency
        self.increaseContrast = increaseContrast
        self.lowPowerMode = lowPowerMode
        self.applicationActive = applicationActive
        self.windowVisible = windowVisible
    }

    var shouldAnimate: Bool {
        userEnabled
            && !reduceMotion
            && !reduceTransparency
            && !increaseContrast
            && !lowPowerMode
            && applicationActive
            && windowVisible
    }

    var usesOpaqueFallback: Bool {
        reduceTransparency || increaseContrast
    }
}
