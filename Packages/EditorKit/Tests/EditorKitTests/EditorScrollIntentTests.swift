@testable import EditorKit
import STTextView
import SwiftUI
import XCTest

@MainActor
final class EditorScrollIntentTests: XCTestCase {
    func testExplicitNavigationIsNotDeduplicatedAgainstViewportReceipt() {
        let textView = STTextView(frame: .zero)
        textView.text = "one\ntwo\nthree\n"
        let proxy = EditorScrollProxy()
        var emittedIntents: [EditorScrollIntent] = []
        proxy.onScrollIntent = { emittedIntents.append($0) }
        proxy.attach(to: textView)
        emittedIntents.removeAll()
        let thirdLineOffset = "one\ntwo\n".utf16.count

        proxy.emitVisibleLine(containingUTF16Offset: thirdLineOffset, in: textView)
        let document = EditorDocumentIdentity(rawValue: "document")
        proxy.emitNavigationLine(
            containingUTF16Offset: thirdLineOffset,
            documentIdentity: document,
            in: textView
        )
        proxy.emitNavigationLine(
            containingUTF16Offset: thirdLineOffset,
            documentIdentity: document,
            in: textView
        )

        XCTAssertEqual(emittedIntents, [
            .viewportChanged(line: 3),
            .navigation(line: 3, documentIdentity: document),
            .navigation(line: 3, documentIdentity: document),
        ])
    }

    /// Scroll sync follows the visible top only. The caret line also went out, so the
    /// preview got two targets per keystroke and showed both, one frame apart.
    func testSelectionChangeDoesNotSendTheCaretLine() {
        let source = "one\ntwo\nthree\n"
        let textView = STTextView(frame: .zero)
        textView.text = source
        let coordinator = MarkdownTextViewCoordinator(
            text: .constant(source),
            selection: .constant(NSRange(location: 0, length: 0))
        )
        let proxy = EditorScrollProxy()
        var emittedIntents: [EditorScrollIntent] = []
        proxy.onScrollIntent = { emittedIntents.append($0) }
        coordinator.attachScrollProxy(proxy, to: textView)
        emittedIntents.removeAll()

        textView.textSelection = NSRange(location: "one\ntwo\n".utf16.count, length: 0)
        coordinator.textViewDidChangeSelection(Notification(
            name: STTextView.didChangeSelectionNotification,
            object: textView
        ))

        XCTAssertFalse(emittedIntents.contains(.viewportChanged(line: 3)), "\(emittedIntents)")
    }
}
