import AppKit
@testable import EditorKit
import MarkdownCore
import STTextView
import XCTest

/// The selected completion row: STTextView fills it white in the light appearance, so its
/// labels must keep their normal dark colors when AppKit marks the row emphasized.
@MainActor
final class CompletionRowLabelTests: XCTestCase {
    func testRowLabelsIgnoreTheEmphasizedStyleOfASelectedRow() {
        let labels = rowLabels(appearance: .aqua)
        XCTAssertEqual(labels.map(\.stringValue), ["swift", "Language"])

        for label in labels {
            // What NSTableRowView passes down for the selected row of the key window.
            label.cell?.backgroundStyle = .emphasized
            XCTAssertEqual(label.cell?.backgroundStyle, .normal, label.stringValue)
        }
    }

    func testSelectedRowLabelsStayDarkInTheLightAppearance() {
        for label in rowLabels(appearance: .aqua) {
            label.cell?.backgroundStyle = .emphasized
            let darkest = darkestInkLuminance(of: label)
            // Emphasized label colors draw at 1.0, invisible on STTextView's white fill.
            XCTAssertLessThan(darkest, 0.5, label.stringValue)
        }
    }

    private func rowLabels(appearance: NSAppearance.Name) -> [NSTextField] {
        let completion = Completion(
            label: "swift",
            insertText: "swift",
            kind: .language,
            replacementRange: NSRange(location: 3, length: 2)
        )
        let textView = STTextView(frame: .zero)
        let view = MarkdownCompletionItem(completion: completion, request: EditorCompletionRequest(in: textView)).view
        view.appearance = NSAppearance(named: appearance)
        view.layoutSubtreeIfNeeded()
        return textFields(in: view)
    }

    private func textFields(in view: NSView) -> [NSTextField] {
        if let field = view as? NSTextField {
            return [field]
        }
        return view.subviews.flatMap(textFields(in:))
    }

    /// Luminance of the darkest pixel the label draws with at least a quarter of full
    /// opacity. The bitmap starts transparent, so every such pixel is text.
    private func darkestInkLuminance(of label: NSTextField) -> CGFloat {
        guard let bitmap = label.bitmapImageRepForCachingDisplay(in: label.bounds) else {
            XCTFail("No bitmap for \(label.stringValue)")
            return 1
        }
        label.cacheDisplay(in: label.bounds, to: bitmap)

        var darkest: CGFloat = 1
        var inkPixels = 0
        for column in 0 ..< bitmap.pixelsWide {
            for row in 0 ..< bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: column, y: row)?.usingColorSpace(.sRGB),
                      color.alphaComponent >= 0.25
                else {
                    continue
                }
                inkPixels += 1
                let luminance = 0.2126 * color.redComponent
                    + 0.7152 * color.greenComponent
                    + 0.0722 * color.blueComponent
                darkest = min(darkest, luminance)
            }
        }
        XCTAssertGreaterThan(inkPixels, 0, label.stringValue)
        return darkest
    }
}
