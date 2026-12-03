@testable import EditorKit
import XCTest

/// Text on Prism Glass keeps WCAG AA contrast (4.5:1) against every pixel of the rendered
/// backdrop it can sit on, in both appearances, under Reduce Transparency's solid veil too.
@MainActor
final class PrismGlassContrastTests: XCTestCase {
    private static let minimumTextContrast = 4.5
    /// Selected text is a passing state: body text keeps 4.5:1 on the selection, and every
    /// other foreground keeps the 3:1 WCAG asks of large text and non-text marks.
    private static let minimumSelectedSyntaxContrast = 3.0
    /// WCAG 1.4.11 for the caret, which is not text.
    private static let minimumCaretContrast = 3.0

    /// The preview stylesheet's `prism-glass` colors are checked against these pixels in
    /// `preview-src/test/prism-glass-theme.test.ts`. They are a little past the extremes the
    /// backdrop renders, and a palette change that renders past them must move both files.
    static let previewDarkWorstBackground = PrismGlassRGBA(hex: 0x584466)
    static let previewLightWorstBackground = PrismGlassRGBA(hex: 0xE0C8E8)

    func testEveryForegroundIsReadableOnTheGlass() throws {
        for variant in [PrismGlassPalette.Variant.dark, .light] {
            let palette = PrismGlassPalette.palette(for: variant)
            for opaque in [false, true] {
                let colors = try PrismGlassBackdropSampler.colors(of: palette, opaque: opaque)
                let label = "\(variant)\(opaque ? " opaque" : "")"
                let glass = try PrismGlassBackdropSampler.range(of: colors)
                for overlay in [nil, palette.text.codeBackground, palette.text.frontmatterBackground] {
                    let range = try overlay
                        .map { try PrismGlassBackdropSampler.range(of: colors, overlay: $0) } ?? glass
                    for foreground in palette.text.readableForegrounds {
                        XCTAssertGreaterThanOrEqual(
                            range.minimumContrast(of: foreground.color),
                            Self.minimumTextContrast,
                            "\(label) \(foreground.name) on \(overlay.map(\.hexDescription) ?? "glass")"
                        )
                    }
                }
                let selection = try PrismGlassBackdropSampler.range(of: colors, overlay: palette.text.selection)
                for foreground in palette.text.readableForegrounds {
                    let minimum = foreground.name == "text"
                        ? Self.minimumTextContrast
                        : Self.minimumSelectedSyntaxContrast
                    XCTAssertGreaterThanOrEqual(
                        selection.minimumContrast(of: foreground.color),
                        minimum,
                        "\(label) \(foreground.name) on the selection"
                    )
                }
                XCTAssertGreaterThanOrEqual(
                    glass.minimumContrast(of: palette.text.caret),
                    Self.minimumCaretContrast,
                    "\(label) caret"
                )
            }
        }
    }

    func testPreviewWorstBackgroundsBoundTheRenderedGlass() throws {
        let dark = try PrismGlassBackdropSampler.range(of: PrismGlassBackdropSampler.colors(of: .dark))
        XCTAssertLessThanOrEqual(
            dark.brightest.relativeLuminance,
            Self.previewDarkWorstBackground.relativeLuminance,
            "dark glass renders \(dark.brightest.hexDescription)"
        )
        let light = try PrismGlassBackdropSampler.range(of: PrismGlassBackdropSampler.colors(of: .light))
        XCTAssertGreaterThanOrEqual(
            light.darkest.relativeLuminance,
            Self.previewLightWorstBackground.relativeLuminance,
            "light glass renders \(light.darkest.hexDescription)"
        )
    }

    func testOpaqueGlassHidesTheLight() throws {
        for variant in [PrismGlassPalette.Variant.dark, .light] {
            let palette = PrismGlassPalette.palette(for: variant)
            let range = try PrismGlassBackdropSampler.range(of: PrismGlassBackdropSampler.colors(
                of: palette,
                opaque: true
            ))
            let veil = palette.veil.withAlpha(1)
            let sheened = palette.sheen.composited(over: veil)
            // Only the veil and the sheen across it remain; 8-bit rendering rounds each channel.
            for color in [range.darkest, range.brightest] {
                let lower = min(veil.relativeLuminance, sheened.relativeLuminance) - 0.01
                let upper = max(veil.relativeLuminance, sheened.relativeLuminance) + 0.01
                XCTAssertTrue(
                    (lower ... upper).contains(color.relativeLuminance),
                    "\(variant) opaque glass renders \(color.hexDescription)"
                )
            }
        }
    }
}

extension PrismGlassRGBA {
    var hexDescription: String {
        let bytes = [red, green, blue].map { Int(($0 * 255).rounded()) }
        return "#" + bytes.map { String(format: "%02X", $0) }.joined()
    }
}
