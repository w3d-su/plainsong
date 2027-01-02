@testable import EditorKitIOS
import MarkdownCore
import SyntaxKit
import UIKit
import XCTest

@MainActor
final class IOSEditorAuditRegressionTests: XCTestCase {
    func testCancelledObservationIsPrunedFromController() {
        let harness = IOSEditorHarness(text: "hello")
        let initialCount = harness.controller.observations.count
        var tokens: [any IOSObservation] = []
        for _ in 0 ..< 10 {
            tokens.append(harness.controller.observe { _ in })
        }
        XCTAssertEqual(harness.controller.observations.count, initialCount + 10)
        tokens.forEach { $0.cancel() }
        XCTAssertEqual(harness.controller.observations.count, initialCount)
    }

    func testThemeDrawsHeadingsSemiboldAndTableMDXAndTSXTokensAsPlainText() {
        let plainKinds: [MarkdownSyntaxToken.Kind] = [
            .tableHeader, .tableDelimiter, .tablePipe, .mdxSource,
            .tsxKeyword, .tsxString, .tsxTag, .tsxAttribute, .tsxPunctuation,
        ]
        for palette in IOSEditorTheme.Palette.allCases {
            let theme = IOSEditorTheme.reading(appearance: .light, pointSize: 13, palette: palette)
            for kind in plainKinds {
                XCTAssertEqual(theme.color(for: kind), theme.baseColor, "\(kind)")
                XCTAssertEqual(theme.font(for: kind), theme.baseFont, "\(kind)")
            }
            let semibold = UIFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
            for kind: MarkdownSyntaxToken.Kind in [.headingMarker, .headingText(level: 1), .strong] {
                let font = theme.font(for: kind)
                XCTAssertEqual(font.fontName, semibold.fontName, "\(kind)")
                XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.traitBold), "\(kind)")
            }
        }
    }

    func testHighlightDiffSkipsUnchangedStorageEdits() {
        let harness = IOSEditorHarness(text: "**bold** plain")
        let covered = NSRange(location: 0, length: iosUTF16("**bold** plain"))
        let tokens = [MarkdownSyntaxToken(kind: .strong, range: NSRange(location: 0, length: 8))]
        XCTAssertTrue(IOSHighlightPresenter.apply(
            tokens: tokens, coveredRange: covered, expectedFragment: "**bold** plain",
            theme: .light, to: harness.textView
        ))

        @MainActor final class EditCounter {
            var count = 0
        }

        let edits = EditCounter()
        let observer = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification,
            object: harness.textView.textStorage,
            queue: nil
        ) { _ in
            MainActor.assumeIsolated { edits.count += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        XCTAssertTrue(IOSHighlightPresenter.apply(
            tokens: tokens, coveredRange: covered, expectedFragment: "**bold** plain",
            theme: .light, to: harness.textView
        ))
        XCTAssertEqual(edits.count, 0, "re-applying identical syntax tokens must skip NSTextStorage edits")
    }
}
