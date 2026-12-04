import AppKit
@testable import EditorKit
import XCTest

@MainActor
final class GlassThemeTests: XCTestCase {
    override func tearDown() {
        MarkdownSyntaxTheme.noteAccessibilityIncreaseContrast(false)
        super.tearDown()
    }

    func testGlassThemesAreBuiltInWithStableIdentifiers() {
        struct Expected {
            let theme: MarkdownEditorTheme
            let identifier: String
            let name: String
            let glass: GlassTheme
        }
        let expected = [
            Expected(theme: .glacierGlass, identifier: "glacier-glass", name: "Glacier Glass", glass: .glacier),
            Expected(theme: .duskGlass, identifier: "dusk-glass", name: "Dusk Glass", glass: .dusk),
            Expected(theme: .frostedGlass, identifier: "frosted-glass", name: "Frosted Glass", glass: .frosted),
        ]
        for item in expected {
            XCTAssertEqual(item.theme.rawValue, item.identifier)
            XCTAssertEqual(item.theme.displayName, item.name)
            XCTAssertEqual(MarkdownEditorTheme(rawValue: item.identifier), item.theme)
            XCTAssertEqual(item.theme.glass, item.glass)
        }
        XCTAssertNil(MarkdownEditorTheme.standard.glass)
        XCTAssertNil(MarkdownEditorTheme.graphite.glass)
        XCTAssertEqual(Set(MarkdownEditorTheme.allCases.compactMap(\.glass)), Set(GlassTheme.allCases))
    }

    /// Equal attributes must be the same objects, or applying a highlight re-sets every run.
    func testColorsAreMadeOncePerTheme() {
        for theme in MarkdownEditorTheme.allCases {
            guard let glass = theme.glass else { continue }
            let first = MarkdownSyntaxTheme.builtIn(theme)
            let second = MarkdownSyntaxTheme.glass(glass)
            XCTAssertTrue(first.textColor === second.textColor, "\(theme)")
            XCTAssertTrue(first.backgroundColor === second.backgroundColor, "\(theme)")
            XCTAssertTrue(first.selectionColor === second.selectionColor, "\(theme)")
            XCTAssertNil(first.gutterBackgroundColor, "the gutter follows the clear editor background")
        }
        XCTAssertFalse(
            MarkdownSyntaxTheme.glass(.glacier).textColor === MarkdownSyntaxTheme.glass(.dusk).textColor,
            "each theme has its own colors"
        )
    }

    func testColorsFollowTheAppearance() throws {
        for glass in GlassTheme.allCases {
            let theme = MarkdownSyntaxTheme.glass(glass)
            let slots: [(NSColor, KeyPath<GlassPalette.Text, GlassRGBA>)] = [
                (theme.textColor, \.text), (theme.mutedColor, \.muted), (theme.headingColor, \.heading),
                (theme.linkColor, \.link), (theme.codeColor, \.code), (theme.codeBackgroundColor, \.codeBackground),
                (theme.frontmatterColor, \.frontmatter), (theme.listMarkerColor, \.listMarker),
                (theme.tsxKeywordColor, \.tsxKeyword), (theme.tsxStringColor, \.tsxString),
                (theme.selectionColor, \.selection), (theme.caretColor, \.caret),
            ]
            for (name, variant) in [(NSAppearance.Name.aqua, GlassPalette.Variant.light), (.darkAqua, .dark)] {
                for (color, slot) in slots {
                    let expected = GlassPalette.palette(for: glass, variant: variant).text[keyPath: slot]
                    let actual = try resolve(color, in: name)
                    let label = "\(glass) \(name) \(slot)"
                    XCTAssertEqual(actual.redComponent, expected.red, accuracy: 0.002, label)
                    XCTAssertEqual(actual.greenComponent, expected.green, accuracy: 0.002, label)
                    XCTAssertEqual(actual.blueComponent, expected.blue, accuracy: 0.002, label)
                    XCTAssertEqual(actual.alphaComponent, expected.alpha, accuracy: 0.002, label)
                }
                XCTAssertEqual(try resolve(theme.backgroundColor, in: name).alphaComponent, 0)
            }
        }
    }

    func testIncreaseContrastFallsBackToTheStandardColors() throws {
        let standard = MarkdownSyntaxTheme.standard
        MarkdownSyntaxTheme.noteAccessibilityIncreaseContrast(true)
        for glass in GlassTheme.allCases {
            let theme = MarkdownSyntaxTheme.glass(glass)
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                XCTAssertEqual(try resolve(theme.textColor, in: name), try resolve(standard.textColor, in: name))
                XCTAssertEqual(
                    try resolve(theme.backgroundColor, in: name),
                    try resolve(standard.backgroundColor, in: name)
                )
            }
        }
        MarkdownSyntaxTheme.noteAccessibilityIncreaseContrast(false)
        XCTAssertEqual(try resolve(MarkdownSyntaxTheme.glass(.frosted).backgroundColor, in: .aqua).alphaComponent, 0)
    }

    func testVariantFollowsTheAppearance() throws {
        let cases: [(NSAppearance.Name, GlassPalette.Variant)] = [
            (.aqua, .light), (.darkAqua, .dark), (.vibrantDark, .dark), (.vibrantLight, .light),
        ]
        for (name, variant) in cases {
            XCTAssertEqual(try GlassPalette.Variant(appearance: XCTUnwrap(NSAppearance(named: name))), variant)
        }
    }

    func testBackdropFollowsTheAccessibilitySettings() {
        for theme in MarkdownEditorTheme.allCases {
            guard let glass = theme.glass else {
                XCTAssertEqual(theme.backdrop(for: .init()), .none, "\(theme)")
                continue
            }
            XCTAssertEqual(theme.backdrop(for: .init()), .glass(glass, .init(animates: true, isOpaque: false)))
            XCTAssertEqual(theme.backdrop(for: .init(reduceMotion: true)), .glass(glass, .init(animates: false)))
            XCTAssertEqual(
                theme.backdrop(for: .init(reduceTransparency: true)),
                .glass(glass, .init(animates: true, isOpaque: true))
            )
            XCTAssertEqual(theme.backdrop(for: .init(reduceMotion: true, increaseContrast: true)), .none)
        }
    }

    func testPalettesCoverEveryThemeAndAppearance() {
        XCTAssertEqual(GlassPalette.all.count, GlassTheme.allCases.count * 2)
        for glass in GlassTheme.allCases {
            for variant in [GlassPalette.Variant.light, .dark] {
                let palette = GlassPalette.palette(for: glass, variant: variant)
                XCTAssertEqual(palette.theme, glass)
                XCTAssertEqual(palette.variant, variant)
                XCTAssertTrue((0 ... 1).contains(palette.blurLimit), "\(glass) \(variant)")
                XCTAssertLessThanOrEqual(palette.grainOpacity, 0.12, "grain stays a texture, not noise")
                XCTAssertLessThan(palette.veil.alpha, 1, "the glass shows what is behind the window")
            }
        }
        XCTAssertNotNil(GlassPalette.palette(for: .glacier, variant: .dark).glow)
        XCTAssertNotNil(GlassPalette.palette(for: .dusk, variant: .light).glow)
        XCTAssertNil(GlassPalette.palette(for: .frosted, variant: .light).glow, "Frosted has no light of its own")
        XCTAssertNil(GlassPalette.palette(for: .frosted, variant: .dark).glow)
    }

    func testGrainIsSeededBalancedAndFaint() throws {
        let bytes = GlassGrain.tileBytes()
        XCTAssertEqual(bytes.count, GlassGrain.tileSize * GlassGrain.tileSize * 4)
        XCTAssertEqual(bytes, GlassGrain.tileBytes(), "every launch gets the same grain")
        XCTAssertNotEqual(bytes, GlassGrain.tileBytes(seed: GlassGrain.seed + 1))
        var light = 0.0
        var dark = 0.0
        let peak = UInt8((GlassGrain.peakAlpha * 255).rounded())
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
        let tile = try XCTUnwrap(GlassGrain.makeTile())
        XCTAssertEqual(tile.width, GlassGrain.tileSize)
        XCTAssertEqual(tile.height, GlassGrain.tileSize)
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
