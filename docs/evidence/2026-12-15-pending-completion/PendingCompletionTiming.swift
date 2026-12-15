@testable import EditorKit
import Foundation
import MarkdownCore
import STTextView
import SwiftUI
import XCTest

@MainActor
final class PendingCompletionTiming: XCTestCase {
    private final class Probe: STTextView {
        var visible = false
        var requests = 0

        override var isCompletionActive: Bool {
            visible
        }

        override func complete(_: Any?) {
            requests += 1
        }
    }

    func testLinkTyping() async {
        for index in 0 ..< 56 {
            for mode in ["idle", "pending", "visible"] {
                let view = Probe(frame: .zero)
                view.text = "[link]()"
                view.textSelection = NSRange(location: 7, length: 0)
                let coordinator = MarkdownTextViewCoordinator(
                    text: .constant("[link]()"),
                    selection: .constant(view.selectedRange())
                )
                view.textDelegate = coordinator
                if mode != "idle" {
                    coordinator.completionRequest = EditorCompletionRequest(in: view)
                    if mode == "pending" {
                        coordinator.completionTask = Task { @MainActor in [] }
                    } else {
                        view.visible = true
                    }
                }
                let selection = view.selectedRange()
                let start = DispatchTime.now().uptimeNanoseconds
                view.insertText("a", replacementRange: selection)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                XCTAssertEqual(view.text, "[link](a)")
                XCTAssertEqual(view.selectedRange(), NSRange(location: 8, length: 0))
                XCTAssertNil(coordinator.completionRequest)
                try? await Task.sleep(for: .milliseconds(5))
                if index >= 6 {
                    print("LINK_TIMING \(mode) \(index) \(elapsed) \(view.requests)")
                }
            }
        }
    }
}
