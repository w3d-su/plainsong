import AppKit
@testable import EditorKit
import XCTest

@MainActor
final class MarkdownSyntaxThemeASCIIFrostTests: XCTestCase {
    func testTransparentUntilIncreaseContrast() {
        let previous = EditorThemeDynamicColor.increaseContrast.withLock { $0 }
        defer { MarkdownSyntaxTheme.noteAccessibilityIncreaseContrast(previous) }

        MarkdownSyntaxTheme.noteAccessibilityIncreaseContrast(false)
        let frost = MarkdownSyntaxTheme.builtIn(.asciiFrost)
        XCTAssertEqual(resolved(frost.backgroundColor, appearance: .aqua).alphaComponent, 0)
        XCTAssertEqual(resolved(frost.backgroundColor, appearance: .darkAqua).alphaComponent, 0)
        XCTAssertNil(frost.gutterBackgroundColor)
        let lightText = resolved(frost.textColor, appearance: .aqua)
        let darkText = resolved(frost.textColor, appearance: .darkAqua)
        XCTAssertGreaterThan(abs(lightText.redComponent - darkText.redComponent), 0.5)

        MarkdownSyntaxTheme.noteAccessibilityIncreaseContrast(true)
        XCTAssertEqual(resolved(frost.backgroundColor, appearance: .aqua).alphaComponent, 1)
        XCTAssertEqual(resolved(frost.backgroundColor, appearance: .darkAqua).alphaComponent, 1)
        XCTAssertEqual(
            resolved(frost.textColor, appearance: .aqua).redComponent,
            resolved(.labelColor, appearance: .aqua).redComponent,
            accuracy: 0.02
        )
        XCTAssertEqual(
            resolved(frost.caretColor, appearance: .darkAqua).greenComponent,
            resolved(.textInsertionPointColor, appearance: .darkAqua).greenComponent,
            accuracy: 0.02
        )
    }

    private func resolved(
        _ color: NSColor,
        appearance name: NSAppearance.Name
    ) -> NSColor {
        guard let drawingAppearance = NSAppearance(named: name) else {
            return color
        }
        var resolved = color
        drawingAppearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB) ?? color
        }
        return resolved
    }
}
