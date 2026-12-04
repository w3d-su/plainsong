@testable import EditorKit
import XCTest

/// Text on every glass theme keeps WCAG AA contrast (4.5:1) against every pixel of the
/// rendered backdrop it can sit on, whatever is behind the window, in both appearances and
/// under Reduce Transparency's solid veil.
@MainActor
final class GlassContrastTests: XCTestCase {
    private static let minimumTextContrast = 4.5
    /// Selected text is a passing state: body text keeps 4.5:1 on the selection, and every
    /// other foreground keeps the 3:1 WCAG asks of large text and non-text marks.
    private static let minimumSelectedSyntaxContrast = 3.0
    /// WCAG 1.4.11 for the caret, which is not text.
    private static let minimumCaretContrast = 3.0

    /// The preview stylesheet's glass theme colors are checked against these pixels in
    /// `preview-src/test/glass-themes.test.ts`: the brightest (dark) and darkest (light) a
    /// little past what each theme renders. A palette change that renders past them must
    /// move both files.
    static func previewWorstBackground(of theme: GlassTheme, _ variant: GlassPalette.Variant) -> GlassRGBA {
        switch (theme, variant) {
        case (.glacier, .light): GlassRGBA(hex: 0xCDCDCD)
        case (.glacier, .dark): GlassRGBA(hex: 0x565656)
        case (.dusk, .light): GlassRGBA(hex: 0xC9C9C9)
        case (.dusk, .dark): GlassRGBA(hex: 0x585858)
        case (.frosted, .light): GlassRGBA(hex: 0xD1D1D1)
        case (.frosted, .dark): GlassRGBA(hex: 0x3C3C3C)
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

    func testPreviewWorstBackgroundsBoundTheRenderedGlass() throws {
        for palette in GlassPalette.all {
            let range = try GlassBackdropSampler.range(of: GlassBackdropSampler.colors(of: palette))
            let worst = Self.previewWorstBackground(of: palette.theme, palette.variant)
            switch palette.variant {
            case .dark:
                XCTAssertLessThanOrEqual(
                    range.brightest.relativeLuminance,
                    worst.relativeLuminance,
                    "\(palette.theme) dark glass renders \(range.brightest.hexDescription)"
                )
            case .light:
                XCTAssertGreaterThanOrEqual(
                    range.darkest.relativeLuminance,
                    worst.relativeLuminance,
                    "\(palette.theme) light glass renders \(range.darkest.hexDescription)"
                )
            }
        }
    }

    func testOpaqueGlassHidesTheLight() throws {
        for palette in GlassPalette.all {
            let range = try GlassBackdropSampler.range(of: GlassBackdropSampler.colors(of: palette, opaque: true))
            let veil = palette.veil.withAlpha(1)
            let sheened = palette.sheen.composited(over: veil)
            // Only the veil and the sheen across it remain; 8-bit rendering rounds each channel.
            for color in [range.darkest, range.brightest] {
                let lower = min(veil.relativeLuminance, sheened.relativeLuminance) - 0.01
                let upper = max(veil.relativeLuminance, sheened.relativeLuminance) + 0.01
                XCTAssertTrue(
                    (lower ... upper).contains(color.relativeLuminance),
                    "\(palette.theme) \(palette.variant) opaque glass renders \(color.hexDescription)"
                )
            }
        }
    }

    /// Every foreground, overlay and caret pairing below its minimum, described for the failure message.
    static func contrastFailures(of palette: GlassPalette, opaque: Bool) throws -> [String] {
        let colors = try GlassBackdropSampler.colors(of: palette, opaque: opaque)
        let label = "\(palette.theme) \(palette.variant)\(opaque ? " opaque" : "")"
        var failures: [String] = []
        func check(_ contrast: Double, _ minimum: Double, _ what: String) {
            if contrast < minimum {
                failures.append("\(label) \(what): \(String(format: "%.2f", contrast)) < \(minimum)")
            }
        }
        let glass = try GlassBackdropSampler.range(of: colors)
        for overlay in [nil, palette.text.codeBackground, palette.text.frontmatterBackground] {
            let range = try overlay.map { try GlassBackdropSampler.range(of: colors, overlay: $0) } ?? glass
            for foreground in palette.text.readableForegrounds {
                check(
                    range.minimumContrast(of: foreground.color),
                    minimumTextContrast,
                    "\(foreground.name) on \(overlay.map(\.hexDescription) ?? "glass")"
                )
            }
        }
        let selection = try GlassBackdropSampler.range(of: colors, overlay: palette.text.selection)
        for foreground in palette.text.readableForegrounds {
            let minimum = foreground.name == "text" ? minimumTextContrast : minimumSelectedSyntaxContrast
            check(selection.minimumContrast(of: foreground.color), minimum, "\(foreground.name) on the selection")
        }
        check(glass.minimumContrast(of: palette.text.caret), minimumCaretContrast, "caret")
        return failures
    }
}

extension GlassRGBA {
    var hexDescription: String {
        let bytes = [red, green, blue].map { Int(($0 * 255).rounded()) }
        return "#" + bytes.map { String(format: "%02X", $0) }.joined()
    }
}
