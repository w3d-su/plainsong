import AppKit
@testable import EditorKit
import XCTest

@MainActor
final class PrismGlassThemeTests: XCTestCase {
    override func tearDown() {
        MarkdownSyntaxTheme.noteAccessibilityIncreaseContrast(false)
        super.tearDown()
    }

    func testIsABuiltInThemeWithAStableIdentifier() {
        XCTAssertEqual(MarkdownEditorTheme.prismGlass.rawValue, "prism-glass")
        XCTAssertEqual(MarkdownEditorTheme.prismGlass.displayName, "Prism Glass")
        XCTAssertEqual(MarkdownEditorTheme(rawValue: "prism-glass"), .prismGlass)
    }

    /// Equal attributes must be the same objects, or applying a highlight re-sets every run.
    func testColorsAreMadeOnce() {
        let first = MarkdownSyntaxTheme.builtIn(.prismGlass)
        let second = MarkdownSyntaxTheme.prismGlass
        XCTAssertTrue(first.textColor === second.textColor)
        XCTAssertTrue(first.backgroundColor === second.backgroundColor)
        XCTAssertTrue(first.selectionColor === second.selectionColor)
        XCTAssertNil(first.gutterBackgroundColor, "the gutter follows the clear editor background")
    }

    func testColorsFollowTheAppearance() throws {
        let theme = MarkdownSyntaxTheme.prismGlass
        let slots: [(NSColor, KeyPath<PrismGlassPalette.Text, PrismGlassRGBA>)] = [
            (theme.textColor, \.text), (theme.mutedColor, \.muted), (theme.headingColor, \.heading),
            (theme.linkColor, \.link), (theme.codeColor, \.code), (theme.codeBackgroundColor, \.codeBackground),
            (theme.frontmatterColor, \.frontmatter), (theme.listMarkerColor, \.listMarker),
            (theme.tsxKeywordColor, \.tsxKeyword), (theme.tsxStringColor, \.tsxString),
            (theme.selectionColor, \.selection), (theme.caretColor, \.caret),
        ]
        for (name, variant) in [(NSAppearance.Name.aqua, PrismGlassPalette.Variant.light), (.darkAqua, .dark)] {
            for (color, slot) in slots {
                let expected = PrismGlassPalette.palette(for: variant).text[keyPath: slot]
                let actual = try resolve(color, in: name)
                XCTAssertEqual(actual.redComponent, expected.red, accuracy: 0.002, "\(name) \(slot)")
                XCTAssertEqual(actual.greenComponent, expected.green, accuracy: 0.002, "\(name) \(slot)")
                XCTAssertEqual(actual.blueComponent, expected.blue, accuracy: 0.002, "\(name) \(slot)")
                XCTAssertEqual(actual.alphaComponent, expected.alpha, accuracy: 0.002, "\(name) \(slot)")
            }
            XCTAssertEqual(try resolve(theme.backgroundColor, in: name).alphaComponent, 0)
        }
    }

    func testIncreaseContrastFallsBackToTheStandardColors() throws {
        let theme = MarkdownSyntaxTheme.prismGlass
        let standard = MarkdownSyntaxTheme.standard
        MarkdownSyntaxTheme.noteAccessibilityIncreaseContrast(true)
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            XCTAssertEqual(try resolve(theme.textColor, in: name), try resolve(standard.textColor, in: name))
            XCTAssertEqual(
                try resolve(theme.backgroundColor, in: name),
                try resolve(standard.backgroundColor, in: name)
            )
        }
        MarkdownSyntaxTheme.noteAccessibilityIncreaseContrast(false)
        XCTAssertEqual(try resolve(theme.backgroundColor, in: .aqua).alphaComponent, 0)
    }

    func testVariantFollowsTheAppearance() throws {
        let cases: [(NSAppearance.Name, PrismGlassPalette.Variant)] = [
            (.aqua, .light), (.darkAqua, .dark), (.vibrantDark, .dark), (.vibrantLight, .light),
        ]
        for (name, variant) in cases {
            XCTAssertEqual(try PrismGlassPalette.Variant(appearance: XCTUnwrap(NSAppearance(named: name))), variant)
        }
    }

    func testBackdropFollowsTheAccessibilitySettings() {
        let glass = MarkdownEditorTheme.prismGlass
        XCTAssertEqual(glass.backdrop(for: .init()), .prismGlass(.init(animates: true, isOpaque: false)))
        XCTAssertEqual(glass.backdrop(for: .init(reduceMotion: true)), .prismGlass(.init(animates: false)))
        XCTAssertEqual(
            glass.backdrop(for: .init(reduceTransparency: true)),
            .prismGlass(.init(animates: true, isOpaque: true))
        )
        XCTAssertEqual(glass.backdrop(for: .init(reduceMotion: true, increaseContrast: true)), .none)
        for theme in [MarkdownEditorTheme.standard, .graphite] {
            XCTAssertEqual(theme.backdrop(for: .init()), .none)
        }
    }

    func testGrainIsSeededBalancedAndFaint() throws {
        let bytes = PrismGlassGrain.tileBytes()
        XCTAssertEqual(bytes.count, PrismGlassGrain.tileSize * PrismGlassGrain.tileSize * 4)
        XCTAssertEqual(bytes, PrismGlassGrain.tileBytes(), "every launch gets the same grain")
        XCTAssertNotEqual(bytes, PrismGlassGrain.tileBytes(seed: PrismGlassGrain.seed + 1))
        var light = 0.0
        var dark = 0.0
        let peak = UInt8((PrismGlassGrain.peakAlpha * 255).rounded())
        for pixel in stride(from: 0, to: bytes.count, by: 4) {
            let alpha = bytes[pixel + 3]
            XCTAssertLessThanOrEqual(alpha, peak)
            // Premultiplied white or black specks only, so the grain never tints the glass.
            XCTAssertTrue(bytes[pixel] == 0 || bytes[pixel] == alpha)
            XCTAssertEqual(bytes[pixel], bytes[pixel + 1])
            XCTAssertEqual(bytes[pixel], bytes[pixel + 2])
            if bytes[pixel] > 0 {
                light += Double(alpha)
            } else {
                dark += Double(alpha)
            }
        }
        // Light and dark specks balance, so the grain neither lightens nor darkens the glass.
        XCTAssertEqual(light / (light + dark), 0.5, accuracy: 0.02)
        let tile = try XCTUnwrap(PrismGlassGrain.makeTile())
        XCTAssertEqual(tile.width, PrismGlassGrain.tileSize)
        XCTAssertEqual(tile.height, PrismGlassGrain.tileSize)
        for palette in [PrismGlassPalette.dark, .light] {
            XCTAssertLessThanOrEqual(palette.grainOpacity, 0.12, "grain stays a texture, not noise")
        }
    }

    private func resolve(_ color: NSColor, in name: NSAppearance.Name) throws -> NSColor {
        let appearance = try XCTUnwrap(NSAppearance(named: name), "\(name)")
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB)
        }
        return try XCTUnwrap(resolved)
    }
}
