import AppKit
@testable import EditorKit
import MarkdownCore
import SwiftUI
import XCTest

@MainActor
final class MarkdownSyntaxThemePresetTests: XCTestCase {
    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testBuiltInEditorThemeEnumRemainsUnchanged() {
        XCTAssertEqual(MarkdownEditorTheme.allCases.map(\.displayName), ["Plainsong", "Graphite"])
        XCTAssertEqual(CustomThemeDocument.builtInIdentifiers, ["standard", "graphite"])
    }

    func testASCIIFrostPresetResolvesLightAndDarkTokensWithTranslucency() throws {
        let previousContrast = EditorThemeDynamicColor.increaseContrast.withLock { $0 }
        let previousTransparency = EditorThemeDynamicColor.reduceTransparency.withLock { $0 }
        defer {
            EditorThemeDynamicColor.increaseContrast.withLock { $0 = previousContrast }
            EditorThemeDynamicColor.reduceTransparency.withLock { $0 = previousTransparency }
        }
        EditorThemeDynamicColor.increaseContrast.withLock { $0 = false }
        EditorThemeDynamicColor.reduceTransparency.withLock { $0 = false }

        let theme = MarkdownSyntaxTheme.preset(.asciiFrost)
        let darkText = rgba(theme.textColor, appearance: .darkAqua)
        XCTAssertEqual(darkText.red, 0xE6 / 255, accuracy: 0.01)
        XCTAssertEqual(darkText.green, 0xF1 / 255, accuracy: 0.01)
        XCTAssertEqual(darkText.blue, 0xF5 / 255, accuracy: 0.01)
        XCTAssertEqual(darkText.alpha, 1.0, accuracy: 0.01)

        let lightText = rgba(theme.textColor, appearance: .aqua)
        XCTAssertEqual(lightText.red, 0x0F / 255, accuracy: 0.01)
        XCTAssertEqual(lightText.green, 0x17 / 255, accuracy: 0.01)
        XCTAssertEqual(lightText.blue, 0x2A / 255, accuracy: 0.01)

        let darkBg = rgba(theme.backgroundColor, appearance: .darkAqua)
        XCTAssertEqual(darkBg.red, 0x0B / 255, accuracy: 0.01)
        XCTAssertEqual(darkBg.alpha, 0.82, accuracy: 0.01)

        let lightBg = rgba(theme.backgroundColor, appearance: .aqua)
        XCTAssertEqual(lightBg.red, 0xF5 / 255, accuracy: 0.01)
        XCTAssertEqual(lightBg.alpha, 0.86, accuracy: 0.01)

        let gutter = try XCTUnwrap(theme.gutterBackgroundColor)
        XCTAssertEqual(rgba(gutter, appearance: .darkAqua).alpha, 0.74, accuracy: 0.01)
        XCTAssertEqual(rgba(gutter, appearance: .aqua).alpha, 0.78, accuracy: 0.01)

        let lineHighlight = try XCTUnwrap(theme.selectedLineHighlightColor)
        XCTAssertEqual(rgba(lineHighlight, appearance: .darkAqua).alpha, 0.08, accuracy: 0.01)
        XCTAssertEqual(rgba(lineHighlight, appearance: .aqua).alpha, 0.06, accuracy: 0.01)

        let separator = try XCTUnwrap(theme.gutterSeparatorColor)
        XCTAssertEqual(rgba(separator, appearance: .darkAqua).alpha, 0.22, accuracy: 0.01)
        XCTAssertEqual(rgba(separator, appearance: .aqua).alpha, 0.18, accuracy: 0.01)

        // Repeated calls must return equal named colors so TextKit skips redundant re-typeset.
        let second = MarkdownSyntaxTheme.preset(.asciiFrost)
        XCTAssertEqual(theme.textColor, second.textColor)
        XCTAssertEqual(theme.backgroundColor, second.backgroundColor)
        XCTAssertEqual(theme.selectedLineHighlightColor, second.selectedLineHighlightColor)
        XCTAssertEqual(theme.gutterSeparatorColor, second.gutterSeparatorColor)
    }

    func testASCIIFrostPresetHonorsReduceTransparencyAndIncreaseContrast() throws {
        let previousContrast = EditorThemeDynamicColor.increaseContrast.withLock { $0 }
        let previousTransparency = EditorThemeDynamicColor.reduceTransparency.withLock { $0 }
        defer {
            EditorThemeDynamicColor.increaseContrast.withLock { $0 = previousContrast }
            EditorThemeDynamicColor.reduceTransparency.withLock { $0 = previousTransparency }
        }

        let theme = MarkdownSyntaxTheme.preset(.asciiFrost)
        let gutter = try XCTUnwrap(theme.gutterBackgroundColor)
        let separator = try XCTUnwrap(theme.gutterSeparatorColor)

        EditorThemeDynamicColor.increaseContrast.withLock { $0 = false }
        EditorThemeDynamicColor.reduceTransparency.withLock { $0 = true }
        XCTAssertEqual(rgba(theme.backgroundColor, appearance: .darkAqua).alpha, 1.0, accuracy: 0.01)
        XCTAssertEqual(rgba(theme.backgroundColor, appearance: .aqua).alpha, 1.0, accuracy: 0.01)
        XCTAssertEqual(rgba(gutter, appearance: .darkAqua).alpha, 1.0, accuracy: 0.01)
        XCTAssertEqual(rgba(gutter, appearance: .aqua).alpha, 1.0, accuracy: 0.01)
        XCTAssertEqual(rgba(theme.codeBackgroundColor, appearance: .darkAqua).alpha, 0.96, accuracy: 0.01)

        EditorThemeDynamicColor.increaseContrast.withLock { $0 = true }
        let contrastedText = rgba(theme.textColor, appearance: .aqua)
        let standardText = rgba(MarkdownSyntaxTheme.standard.textColor, appearance: .aqua)
        XCTAssertEqual(contrastedText.red, standardText.red, accuracy: 0.02)
        XCTAssertEqual(contrastedText.green, standardText.green, accuracy: 0.02)
        XCTAssertEqual(contrastedText.blue, standardText.blue, accuracy: 0.02)
        XCTAssertGreaterThanOrEqual(rgba(separator, appearance: .darkAqua).alpha, 0.38)
        XCTAssertGreaterThanOrEqual(rgba(separator, appearance: .aqua).alpha, 0.38)
    }

    func testHighlightServiceUsesAndCachesPresetOverride() async throws {
        let previousContrast = EditorThemeDynamicColor.increaseContrast.withLock { $0 }
        defer { EditorThemeDynamicColor.increaseContrast.withLock { $0 = previousContrast } }
        EditorThemeDynamicColor.increaseContrast.withLock { $0 = false }

        #if DEBUG
            let previousResolves = EditorThemeResolutionProbe.count.withLock { $0 }
            defer { EditorThemeResolutionProbe.count.withLock { $0 = previousResolves } }
            EditorThemeResolutionProbe.count.withLock { $0 = 0 }
        #endif

        let service = MarkdownHighlightService()
        let first = await service.highlight(
            "# Heading\n",
            fileKind: .markdown,
            visibleRange: NSRange(location: 0, length: 10),
            theme: .standard,
            syntaxPresetOverride: .asciiFrost,
            fontName: MarkdownSyntaxHighlighter.systemMonospacedFontName,
            fontSize: 13
        )
        _ = await service.highlight(
            "# Heading\n",
            fileKind: .markdown,
            visibleRange: NSRange(location: 0, length: 10),
            theme: .standard,
            syntaxPresetOverride: .asciiFrost,
            fontName: MarkdownSyntaxHighlighter.systemMonospacedFontName,
            fontSize: 13
        )

        #if DEBUG
            XCTAssertEqual(EditorThemeResolutionProbe.count.withLock { $0 }, 1)
        #endif

        let headingColor = try XCTUnwrap(
            NSAttributedString(first.text).attribute(.foregroundColor, at: 2, effectiveRange: nil) as? NSColor
        )
        let darkHeading = rgba(headingColor, appearance: .darkAqua)
        XCTAssertEqual(darkHeading.red, 0x67 / 255, accuracy: 0.01)
        XCTAssertEqual(darkHeading.green, 0xE8 / 255, accuracy: 0.01)
        XCTAssertEqual(darkHeading.blue, 0xF9 / 255, accuracy: 0.01)
    }

    func testChromeAppliesAndRestoresSelectedLineHighlightAndGutterSeparator() throws {
        let frame = NSRect(x: 0, y: 0, width: 520, height: 180)
        let scrollView = MarkdownSTTextView.scrollableTextView(frame: frame)
        let textView = try XCTUnwrap(scrollView.documentView as? MarkdownSTTextView)
        let preset = MarkdownSyntaxTheme.preset(.asciiFrost)

        EditorSyntaxThemeChrome.apply(
            preset,
            showsLineNumbers: true,
            font: MarkdownSyntaxHighlighter.defaultFont,
            to: textView
        )
        XCTAssertEqual(textView.selectedLineHighlightColor, preset.selectedLineHighlightColor)
        XCTAssertEqual(textView.lineNumberGutter?.style.separatorColor, preset.gutterSeparatorColor)

        EditorSyntaxThemeChrome.apply(
            .standard,
            showsLineNumbers: true,
            font: MarkdownSyntaxHighlighter.defaultFont,
            to: textView
        )
        XCTAssertEqual(textView.selectedLineHighlightColor, EditorSyntaxThemeChrome.defaultSelectedLineHighlightColor)
        XCTAssertNil(textView.lineNumberGutter?.style.separatorColor)
    }

    private struct RGBAComponents {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat
    }

    private func rgba(
        _ color: NSColor,
        appearance name: NSAppearance.Name
    ) -> RGBAComponents {
        guard let drawingAppearance = NSAppearance(named: name) else {
            return RGBAComponents(red: 0, green: 0, blue: 0, alpha: 0)
        }
        var resolved = color
        drawingAppearance.performAsCurrentDrawingAppearance {
            guard let converted = color.cgColor.converted(
                to: CGColorSpaceCreateDeviceRGB(),
                intent: .defaultIntent,
                options: nil
            ), let matched = NSColor(cgColor: converted)?.usingColorSpace(.sRGB) else {
                return
            }
            resolved = matched
        }
        return RGBAComponents(
            red: resolved.redComponent,
            green: resolved.greenComponent,
            blue: resolved.blueComponent,
            alpha: resolved.alphaComponent
        )
    }
}
