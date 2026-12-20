@testable import EditorKit
import XCTest

/// Text on every glass theme keeps WCAG AA contrast (4.5:1) against the rendered backdrop it
/// can sit on, whatever is behind the window, in both appearances and under Reduce
/// Transparency's solid veil.
///
/// The backdrop is every pixel the smooth layers render, with the film grain above them
/// averaged over its tile (`GlassBackdropSampler`, `GlassGrainModel`). The grain's light
/// and dark specks balance, so the average pulls a pixel toward mid-gray, which costs both
/// light and dark glass 2 to 3% of their contrast. That average is the luminance around
/// a glyph, and the 4.5:1 is held against it.
///
/// A single speck is not held to 4.5:1. It is static, one point wide, and at its strongest
/// (about 6% of the tile) lowers the contrast of the stroke beside it by up to a fifth. It
/// is texture on the background, not a background a glyph sits on, so text is held to 3:1
/// even under the strongest speck. That bound also keeps the grain from growing into one.
@MainActor
final class GlassContrastTests: XCTestCase {
    private static let minimumTextContrast = 4.5
    /// Selected text is a passing state: body text keeps 4.5:1 on the selection, and every
    /// other foreground keeps the 3:1 WCAG asks of large text and non-text marks.
    private static let minimumSelectedSyntaxContrast = 3.0
    /// WCAG 1.4.11 for the caret, which is not text.
    private static let minimumCaretContrast = 3.0
    /// Text under the single strongest grain speck: the 3:1 WCAG asks of large text and
    /// non-text marks, as a bound on the grain, not an AA claim.
    private static let minimumSpeckContrast = 3.0

    /// The preview stylesheet's glass theme colors are checked against these pixels in
    /// `preview-src/test/glass-themes.test.ts`: the brightest (dark) and darkest (light) a
    /// little past what each theme renders under its averaged grain. A palette or grain
    /// change that renders past them must move both files.
    static func previewWorstBackground(of theme: GlassTheme, _ variant: GlassPalette.Variant) -> GlassRGBA {
        switch (theme, variant) {
        case (.glacier, .light): GlassRGBA(hex: 0xCBCBCB)
        case (.glacier, .dark): GlassRGBA(hex: 0x585858)
        case (.dusk, .light): GlassRGBA(hex: 0xC7C7C7)
        case (.dusk, .dark): GlassRGBA(hex: 0x5A5A5A)
        case (.frosted, .light): GlassRGBA(hex: 0xCFCFCF)
        case (.frosted, .dark): GlassRGBA(hex: 0x3F3F3F)
        }
    }

    func testEveryForegroundIsReadableOnTheGlass() throws {
        for palette in GlassPalette.all {
            for opaque in [false, true] {
                let failures = try Self.contrastFailures(of: palette, opaque: opaque)
                XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
            }
        }
    }

    func testSpeckBoundsMatchEveryGrainAndBackgroundCombination() throws {
        // Tiny premultiplied tile with two strengths of each grain color and a clear pixel.
        let tile: [UInt8] = [
            0, 0, 0, 0, 0, 0, 0, 32, 0, 0, 0, 96, 48, 48, 48, 48, 128, 128, 128, 128,
        ]
        let colors = [GlassRGBA(hex: 0x6789AB), GlassRGBA(hex: 0x263544), GlassRGBA(hex: 0xBCACFC)]
        for opacity in [0.0, 0.75] {
            let grain = GlassGrainModel(opacity: opacity, bytes: tile)
            let backdrop = GlassBackdropSampler.Backdrop(colors: colors, grain: grain)
            for overlay in [nil, GlassRGBA(hex: 0xDA5131, alpha: 0.4)] {
                let samples = colors.flatMap { color in
                    grain.specks.map { speck in
                        let surface = speck.color.composited(over: color)
                        return (overlay?.composited(over: surface) ?? surface).relativeLuminance
                    }
                }
                let bounds = try backdrop.ranges(under: overlay).speck
                XCTAssertEqual(bounds.darkest, try XCTUnwrap(samples.min()))
                XCTAssertEqual(bounds.brightest, try XCTUnwrap(samples.max()))
            }
        }
    }

    func testPreviewWorstBackgroundsBoundTheRenderedGlass() throws {
        for palette in GlassPalette.all {
            let range = try GlassBackdropSampler.backdrop(of: palette).ranges().average
            let worst = Self.previewWorstBackground(of: palette.theme, palette.variant)
            switch palette.variant {
            case .dark:
                XCTAssertLessThanOrEqual(
                    range.brightest,
                    worst.relativeLuminance,
                    "\(palette.theme) dark glass renders \(GlassRGBA.gray(luminance: range.brightest).hexDescription)"
                )
            case .light:
                XCTAssertGreaterThanOrEqual(
                    range.darkest,
                    worst.relativeLuminance,
                    "\(palette.theme) light glass renders \(GlassRGBA.gray(luminance: range.darkest).hexDescription)"
                )
            }
        }
    }

    func testOpaqueGlassHidesTheLight() throws {
        for palette in GlassPalette.all {
            let backdrop = try GlassBackdropSampler.backdrop(of: palette, opaque: true)
            XCTAssertEqual(backdrop.grain.specks.map(\.color.alpha), [0], "the solid veil hides the grain")
            let range = try backdrop.ranges().average
            let veil = palette.veil.withAlpha(1)
            let sheened = palette.sheen.composited(over: veil)
            // Only the veil and the sheen across it remain; 8-bit rendering rounds each channel.
            for luminance in [range.darkest, range.brightest] {
                let lower = min(veil.relativeLuminance, sheened.relativeLuminance) - 0.01
                let upper = max(veil.relativeLuminance, sheened.relativeLuminance) + 0.01
                XCTAssertTrue(
                    (lower ... upper).contains(luminance),
                    "\(palette.theme) \(palette.variant) opaque glass renders "
                        + GlassRGBA.gray(luminance: luminance).hexDescription
                )
            }
        }
    }

    /// Every foreground, overlay and caret pairing below its minimum, described for the failure message.
    static func contrastFailures(of palette: GlassPalette, opaque: Bool) throws -> [String] {
        let backdrop = try GlassBackdropSampler.backdrop(of: palette, opaque: opaque)
        let label = "\(palette.theme) \(palette.variant)\(opaque ? " opaque" : "")"
        var failures: [String] = []
        func check(_ contrast: Double, _ minimum: Double, _ what: String) {
            if contrast < minimum {
                failures.append("\(label) \(what): \(String(format: "%.2f", contrast)) < \(minimum)")
            }
        }
        let glass = try backdrop.ranges()
        for overlay in [nil, palette.text.codeBackground, palette.text.frontmatterBackground] {
            let ranges = try overlay.map { try backdrop.ranges(under: $0) } ?? glass
            let surface = overlay.map(\.hexDescription) ?? "glass"
            for foreground in palette.text.readableForegrounds {
                check(
                    ranges.average.minimumContrast(of: foreground.color),
                    minimumTextContrast,
                    "\(foreground.name) on \(surface)"
                )
                check(
                    ranges.speck.minimumContrast(of: foreground.color),
                    minimumSpeckContrast,
                    "\(foreground.name) at the strongest grain speck on \(surface)"
                )
            }
        }
        let selection = try backdrop.ranges(under: palette.text.selection).average
        for foreground in palette.text.readableForegrounds {
            let minimum = foreground.name == "text" ? minimumTextContrast : minimumSelectedSyntaxContrast
            check(selection.minimumContrast(of: foreground.color), minimum, "\(foreground.name) on the selection")
        }
        check(glass.average.minimumContrast(of: palette.text.caret), minimumCaretContrast, "caret")
        return failures
    }
}

extension GlassRGBA {
    /// The gray with this relative luminance, to name a luminance in a failure message.
    static func gray(luminance: Double) -> GlassRGBA {
        let value = luminance <= 0.003_130_8 ? luminance * 12.92 : 1.055 * pow(luminance, 1 / 2.4) - 0.055
        return GlassRGBA(red: value, green: value, blue: value)
    }

    var hexDescription: String {
        let bytes = [red, green, blue].map { Int(($0 * 255).rounded()) }
        return "#" + bytes.map { String(format: "%02X", $0) }.joined()
    }
}
