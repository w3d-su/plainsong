import AppKit
@testable import EditorKit
import XCTest

final class MarkdownSyntaxThemeASCIIGlassTests: XCTestCase {
    func testOnlyASCIIGlassHasAClearBackground() {
        XCTAssertEqual(MarkdownEditorTheme(rawValue: "ascii-glass"), .asciiGlass)
        XCTAssertEqual(MarkdownEditorTheme.allCases.filter(\.hasClearBackground), [.asciiGlass])
    }

    func testPaletteFollowsAppearanceOverAClearBackground() {
        let previous = EditorThemeDynamicColor.increaseContrast.withLock { $0 }
        defer { EditorThemeDynamicColor.increaseContrast.withLock { $0 = previous } }
        EditorThemeDynamicColor.increaseContrast.withLock { $0 = false }
        let theme = MarkdownSyntaxTheme.builtIn(.asciiGlass)

        let lightHeading = rgba(theme.headingColor, .aqua)
        let darkHeading = rgba(theme.headingColor, .darkAqua)
        XCTAssertEqual(lightHeading.green, 0x7A / 255, accuracy: 0.02)
        XCTAssertEqual(darkHeading.green, 1, accuracy: 0.02)
        XCTAssertGreaterThan(rgba(theme.textColor, .darkAqua).green, rgba(theme.textColor, .aqua).green)

        XCTAssertEqual(rgba(theme.backgroundColor, .aqua).alpha, 0, accuracy: 0.001)
        XCTAssertEqual(rgba(theme.backgroundColor, .darkAqua).alpha, 0, accuracy: 0.001)
        XCTAssertGreaterThan(rgba(theme.selectionColor, .darkAqua).alpha, 0)
        XCTAssertLessThan(rgba(theme.selectionColor, .darkAqua).alpha, 1)
    }

    func testIncreaseContrastUsesTheStandardColorsAndAnOpaqueBackground() {
        let previous = EditorThemeDynamicColor.increaseContrast.withLock { $0 }
        defer { EditorThemeDynamicColor.increaseContrast.withLock { $0 = previous } }
        let theme = MarkdownSyntaxTheme.builtIn(.asciiGlass)
        let standard = MarkdownSyntaxTheme.standard

        EditorThemeDynamicColor.increaseContrast.withLock { $0 = true }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            XCTAssertEqual(rgba(theme.backgroundColor, appearance).alpha, 1, accuracy: 0.001)
            assertEqual(rgba(theme.backgroundColor, appearance), rgba(standard.backgroundColor, appearance))
            assertEqual(rgba(theme.textColor, appearance), rgba(standard.textColor, appearance))
            assertEqual(rgba(theme.headingColor, appearance), rgba(standard.headingColor, appearance))
        }

        // Asked again, the built-in palette is the standard one, so the chrome reassigns it.
        XCTAssertTrue(MarkdownSyntaxTheme.builtIn(.asciiGlass).backgroundColor === standard.backgroundColor)

        // The named colors follow the setting back without being rebuilt.
        EditorThemeDynamicColor.increaseContrast.withLock { $0 = false }
        XCTAssertEqual(rgba(theme.backgroundColor, .aqua).alpha, 0, accuracy: 0.001)
        XCTAssertFalse(MarkdownSyntaxTheme.builtIn(.asciiGlass).backgroundColor === standard.backgroundColor)
    }

    /// STTextView fixes its layer background when the color is assigned. Reapplying the
    /// built-in palette after Increase Contrast changes must reach that layer.
    @MainActor
    func testReappliedChromeFollowsIncreaseContrast() throws {
        let previous = EditorThemeDynamicColor.increaseContrast.withLock { $0 }
        defer { EditorThemeDynamicColor.increaseContrast.withLock { $0 = previous } }
        let textView = MarkdownSTTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        func reapply(increaseContrast: Bool) throws -> CGFloat {
            EditorThemeDynamicColor.increaseContrast.withLock { $0 = increaseContrast }
            EditorSyntaxThemeChrome.apply(
                .builtIn(.asciiGlass),
                showsLineNumbers: false,
                font: font,
                to: textView
            )
            return try XCTUnwrap(textView.layer?.backgroundColor).alpha
        }

        XCTAssertEqual(try reapply(increaseContrast: false), 0, accuracy: 0.001)
        XCTAssertEqual(try reapply(increaseContrast: true), 1, accuracy: 0.001)
        XCTAssertEqual(try reapply(increaseContrast: false), 0, accuracy: 0.001)
    }

    private func assertEqual(_ lhs: RGBA, _ rhs: RGBA, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(lhs.red, rhs.red, accuracy: 0.02, file: file, line: line)
        XCTAssertEqual(lhs.green, rhs.green, accuracy: 0.02, file: file, line: line)
        XCTAssertEqual(lhs.blue, rhs.blue, accuracy: 0.02, file: file, line: line)
        XCTAssertEqual(lhs.alpha, rhs.alpha, accuracy: 0.02, file: file, line: line)
    }

    private func rgba(_ color: NSColor, _ name: NSAppearance.Name) -> RGBA {
        guard let appearance = NSAppearance(named: name) else { return RGBA(red: 0, green: 0, blue: 0, alpha: 0) }
        var components: [CGFloat] = [0, 0, 0, 0]
        appearance.performAsCurrentDrawingAppearance {
            let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
            if let converted = color.cgColor.converted(to: srgb, intent: .defaultIntent, options: nil),
               let values = converted.components, values.count == 4
            {
                components = values
            }
        }
        return RGBA(red: components[0], green: components[1], blue: components[2], alpha: components[3])
    }
}

private struct RGBA {
    var red: CGFloat
    var green: CGFloat
    var blue: CGFloat
    var alpha: CGFloat
}
