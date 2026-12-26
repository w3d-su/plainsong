@testable import EditorKit
import Foundation
import MarkdownCore
import STTextView
import SwiftUI
import XCTest

extension CompletionSupportTests {
    static func text(in textView: STTextView) -> String {
        MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
    }

    static func makeCoordinator(
        fileKind: FileKind,
        textView: STTextView
    ) -> MarkdownTextViewCoordinator {
        let coordinator = MarkdownTextViewCoordinator(
            text: .constant(text(in: textView)),
            selection: .constant(textView.selectedRange())
        )
        let commandProxy = EditorCommandProxy()
        commandProxy.update(fileKind: fileKind)
        coordinator.attachCommandProxy(commandProxy, to: textView)
        return coordinator
    }

    static func insertionTextRange(in textView: STTextView) -> NSTextRange {
        let contentManager = textView.textContentManager
        let documentStart = contentManager.documentRange.location
        let location = contentManager.location(
            documentStart,
            offsetBy: textView.selectedRange().location
        ) ?? contentManager.documentRange.endLocation
        return NSTextRange(location: location, end: location)!
    }

    static func textLocation(in textView: STTextView) -> any NSTextLocation {
        insertionTextRange(in: textView).location
    }
}

@MainActor
final class CompletionProbeTextView: STTextView {
    let requestedCompletion = XCTestExpectation(description: "The editor requested completions")
    var requestCount = 0
    var presentsSuggestionsOnRequest = false
    var showingSuggestions = false

    override var isCompletionActive: Bool {
        showingSuggestions
    }

    override func complete(_: Any?) {
        requestCount += 1
        if presentsSuggestionsOnRequest { showingSuggestions = true }
        requestedCompletion.fulfill()
    }

    override func cancelComplete(_ sender: Any?) {
        showingSuggestions = false
        super.cancelComplete(sender)
    }
}
