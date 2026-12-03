import AppKit
@testable import EditorKit
import XCTest

@MainActor
final class MarkdownSyntaxThemeASCIIGlassTests: XCTestCase {
    override func tearDown() async throws {
        EditorThemeDynamicColor.increaseContrast.withLock { $0 = false }
    }

    func testClearBackgroundInBothAppearances() {
        XCTAssertTrue(MarkdownEditorTheme.asciiGlass.hasClearBackground)
        XCTAssertFalse(MarkdownEditorTheme.standard.hasClearBackground)
        XCTAssertFalse(MarkdownEditorTheme.graphite.hasClearBackground)

        let theme = MarkdownSyntaxTheme.asciiGlass
        XCTAssertEqual(alpha(theme.backgroundColor, appearance: .aqua), 0, accuracy: 0.001)
        XCTAssertEqual(alpha(theme.backgroundColor, appearance: .darkAqua), 0, accuracy: 0.001)
    }

    func testSlotsDifferPerAppearanceAndMatchThePreviewPalette() {
        let theme = MarkdownSyntaxTheme.asciiGlass
        let lightHeading = components(theme.headingColor, appearance: .aqua)
        let darkHeading = components(theme.headingColor, appearance: .darkAqua)
        XCTAssertFalse(
            lightHeading.red == darkHeading.red
                && lightHeading.green == darkHeading.green
                && lightHeading.blue == darkHeading.blue,
            "heading color must differ across appearances"
        )
        // Phosphor mint headings in dark, deep teal in light.
        XCTAssertEqual(darkHeading.green, 0xF3 / 255, accuracy: 0.01)
        XCTAssertEqual(lightHeading.green, 0x72 / 255, accuracy: 0.01)
        // Text and caret stay opaque in both appearances.
        XCTAssertEqual(alpha(theme.textColor, appearance: .darkAqua), 1, accuracy: 0.001)
        XCTAssertEqual(alpha(theme.textColor, appearance: .aqua), 1, accuracy: 0.001)
        XCTAssertEqual(alpha(theme.caretColor, appearance: .darkAqua), 1, accuracy: 0.001)
    }

    func testIncreaseContrastFallsBackToTheOpaqueStandardColors() {
        let theme = MarkdownSyntaxTheme.asciiGlass
        EditorThemeDynamicColor.increaseContrast.withLock { $0 = true }
        let background = alpha(theme.backgroundColor, appearance: .darkAqua)
        XCTAssertEqual(background, 1, accuracy: 0.001)
        let fallback = components(MarkdownSyntaxTheme.standard.textColor, appearance: .darkAqua)
        let resolved = components(theme.textColor, appearance: .darkAqua)
        XCTAssertEqual(resolved.red, fallback.red, accuracy: 0.01)
        XCTAssertEqual(resolved.green, fallback.green, accuracy: 0.01)
        XCTAssertEqual(resolved.blue, fallback.blue, accuracy: 0.01)
    }

    func testPaletteIsBuiltOncePerProcess() {
        // The highlighter resolves the built-in theme on every pass; registration of new
        // dynamic colors each time would waste named colors.
        XCTAssertTrue(MarkdownSyntaxTheme.asciiGlass.textColor === MarkdownSyntaxTheme.asciiGlass.textColor)
    }

    private func alpha(_ color: NSColor, appearance name: NSAppearance.Name) -> CGFloat {
        guard let drawingAppearance = NSAppearance(named: name) else { return -1 }
        var resolved: CGFloat = -1
        drawingAppearance.performAsCurrentDrawingAppearance {
            resolved = color.cgColor.alpha
        }
        return resolved
    }

    private func components(
        _ color: NSColor,
        appearance name: NSAppearance.Name
    ) -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
        guard let drawingAppearance = NSAppearance(named: name) else { return (0, 0, 0) }
        var resolved = (red: CGFloat(0), green: CGFloat(0), blue: CGFloat(0))
        drawingAppearance.performAsCurrentDrawingAppearance {
            guard let converted = color.cgColor.converted(
                to: CGColorSpaceCreateDeviceRGB(),
                intent: .defaultIntent,
                options: nil
            ), let matched = NSColor(cgColor: converted)?.usingColorSpace(.sRGB) else {
                return
            }
            resolved = (matched.redComponent, matched.greenComponent, matched.blueComponent)
        }
        return resolved
    }
}
