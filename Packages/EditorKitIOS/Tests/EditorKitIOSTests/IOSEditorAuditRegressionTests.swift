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

    func testThemeHighlightsMDXTSXAndTableTokensAndUsesSystemBoldForCJK() {
        let light = UITraitCollection(userInterfaceStyle: .light)
        for palette in IOSEditorTheme.Palette.allCases {
            let theme = IOSEditorTheme.reading(appearance: .light, pointSize: 13, palette: palette)
            let base = theme.baseColor.resolvedColor(with: light)
            XCTAssertFalse(theme.color(for: .tsxKeyword).resolvedColor(with: light).isEqual(base))
            XCTAssertFalse(theme.color(for: .tsxString).resolvedColor(with: light).isEqual(base))
            XCTAssertFalse(theme.color(for: .tsxTag).resolvedColor(with: light).isEqual(base))
            XCTAssertFalse(theme.color(for: .tsxAttribute).resolvedColor(with: light).isEqual(base))
            XCTAssertFalse(theme.color(for: .tableDelimiter).resolvedColor(with: light).isEqual(base))
            XCTAssertFalse(theme.color(for: .tablePipe).resolvedColor(with: light).isEqual(base))
            let bold = theme.font(for: .strong)
            XCTAssertTrue(bold.fontDescriptor.symbolicTraits.contains(.traitBold))
            XCTAssertTrue(theme.font(for: .tableHeader).fontDescriptor.symbolicTraits.contains(.traitBold))
            XCTAssertTrue(theme.font(for: .tsxKeyword).fontDescriptor.symbolicTraits.contains(.traitBold))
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

        var editNotifications = 0
        let observer = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification,
            object: harness.textView.textStorage,
            queue: nil
        ) { _ in editNotifications += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        XCTAssertTrue(IOSHighlightPresenter.apply(
            tokens: tokens, coveredRange: covered, expectedFragment: "**bold** plain",
            theme: .light, to: harness.textView
        ))
        XCTAssertEqual(editNotifications, 0, "re-applying identical syntax tokens must skip NSTextStorage edits")
    }
}
