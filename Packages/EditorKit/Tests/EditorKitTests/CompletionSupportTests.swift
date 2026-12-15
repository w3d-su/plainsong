@testable import EditorKit
import Foundation
import MarkdownCore
import STTextView
import SwiftUI
import XCTest

@MainActor
final class CompletionSupportTests: XCTestCase {
    func testCompletionTriggersIncludeMarkdownContexts() {
        var didEvaluateImmediateTriggerPrefix = false
        func immediateTriggerPrefix() -> String? {
            didEvaluateImmediateTriggerPrefix = true
            return nil
        }

        XCTAssertTrue(EditorCompletionSupport.shouldTriggerCompletion(
            replacementString: "#",
            emojiShortcodePrefixBeforeChange: immediateTriggerPrefix(),
            linePrefixBeforeChange: immediateTriggerPrefix(),
            fileKind: .markdown
        ))
        XCTAssertFalse(didEvaluateImmediateTriggerPrefix)
        XCTAssertTrue(EditorCompletionSupport.shouldTriggerCompletion(
            replacementString: "<",
            emojiShortcodePrefixBeforeChange: nil,
            linePrefixBeforeChange: nil,
            fileKind: .mdx
        ))
        XCTAssertFalse(EditorCompletionSupport.shouldTriggerCompletion(
            replacementString: "<",
            emojiShortcodePrefixBeforeChange: nil,
            linePrefixBeforeChange: nil,
            fileKind: .markdown
        ))
    }

    func testCoordinatorOpensLanguageListOnFirstInfoCharacterNotThirdBacktick() async {
        for (source, typed, expected) in [
            ("intro\n``", "`", false),
            ("intro\n```", "s", true),
            ("intro\nword", "s", false),
        ] {
            let textView = CompletionProbeTextView(frame: .zero)
            textView.requestedCompletion.isInverted = !expected
            textView.text = source
            textView.textSelection = NSRange(location: source.utf16.count, length: 0)
            let coordinator = Self.makeCoordinator(fileKind: .markdown, textView: textView)
            textView.textDelegate = coordinator
            textView.insertText(typed, replacementRange: textView.selectedRange())
            XCTAssertEqual(Self.text(in: textView), source + typed)
            let result = await XCTWaiter.fulfillment(of: [textView.requestedCompletion], timeout: expected ? 2 : 0.1)
            XCTAssertEqual(result, .completed, source)
            XCTAssertEqual(coordinator.completionRequest != nil, expected, source)
        }
    }

    func testEmojiCompletionRequiresColonPlusTwoCharacters() {
        XCTAssertFalse(EditorCompletionSupport.shouldTriggerCompletion(
            replacementString: ":",
            emojiShortcodePrefixBeforeChange: nil,
            linePrefixBeforeChange: nil,
            fileKind: .markdown
        ))
        XCTAssertFalse(EditorCompletionSupport.shouldTriggerCompletion(
            replacementString: "s",
            emojiShortcodePrefixBeforeChange: "",
            linePrefixBeforeChange: nil,
            fileKind: .markdown
        ))
        XCTAssertTrue(EditorCompletionSupport.shouldTriggerCompletion(
            replacementString: "m",
            emojiShortcodePrefixBeforeChange: "s",
            linePrefixBeforeChange: nil,
            fileKind: .markdown
        ))
        XCTAssertFalse(EditorCompletionSupport.shouldTriggerCompletion(
            replacementString: "a",
            emojiShortcodePrefixBeforeChange: nil,
            linePrefixBeforeChange: nil,
            fileKind: .markdown
        ))
    }

    func testCompletionTriggerUsesBoundedEmojiPrefixInsteadOfWholeLine() {
        let textView = STTextView(frame: .zero)
        textView.text = String(repeating: "x", count: 10000) + " :s"
        textView.textSelection = NSRange(location: Self.text(in: textView).utf16.count, length: 0)

        let emojiPrefix = EditorCompletionSupport.emojiShortcodePrefixBeforeSelection(in: textView)

        XCTAssertEqual(emojiPrefix, "s")
        XCTAssertTrue(EditorCompletionSupport.shouldTriggerCompletion(
            replacementString: "m",
            emojiShortcodePrefixBeforeChange: emojiPrefix,
            linePrefixBeforeChange: nil,
            fileKind: .markdown
        ))
    }

    func testCompletionTriggerDoesNotScanPastBoundedEmojiPrefix() {
        let textView = STTextView(frame: .zero)
        textView.text = ":" + String(repeating: "s", count: 100)
        textView.textSelection = NSRange(location: Self.text(in: textView).utf16.count, length: 0)

        XCTAssertNil(EditorCompletionSupport.emojiShortcodePrefixBeforeSelection(in: textView, limit: 64))
    }

    func testCompletionInsertionReplacesEngineRangeAndMovesSelection() {
        let textView = STTextView(frame: .zero)
        textView.text = "```sw"
        textView.textSelection = NSRange(location: 5, length: 0)
        let completion = Completion(
            label: "swift",
            insertText: "swift",
            kind: .language,
            replacementRange: NSRange(location: 3, length: 2)
        )
        let editingGuard = EditingBehaviorGuard()

        EditorCompletionSupport.insert(completion, into: textView, editingGuard: editingGuard)

        XCTAssertEqual(Self.text(in: textView), "```swift")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 8, length: 0))
        XCTAssertFalse(editingGuard.isApplying)
    }

    func testCompletionInsertionClampsNotFoundReplacementRangeToDocumentStart() {
        let textView = STTextView(frame: .zero)
        textView.text = "body"
        textView.textSelection = NSRange(location: 4, length: 0)
        let completion = Completion(
            label: "title",
            insertText: "title: ",
            kind: .frontmatterKey,
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        let editingGuard = EditingBehaviorGuard()

        EditorCompletionSupport.insert(completion, into: textView, editingGuard: editingGuard)

        XCTAssertEqual(Self.text(in: textView), "title: body")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 7, length: 0))
        XCTAssertFalse(editingGuard.isApplying)
    }

    func testLanguageRowFromBeforeAnotherKeystrokeCannotReplaceTheNewQuery() async throws {
        let view = MarkdownSTTextView(frame: .zero)
        view.text = "```s"
        view.textSelection = NSRange(location: 4, length: 0)
        let coordinator = Self.makeCoordinator(fileKind: .markdown, textView: view)
        let row = try await languageRow("swift", in: view, coordinator: coordinator)
        view.insertText("w", replacementRange: view.selectedRange())
        coordinator.textView(view, insertCompletionItem: row)
        XCTAssertEqual(Self.text(in: view), "```sw")
        XCTAssertEqual(view.selectedRange(), NSRange(location: 5, length: 0))
    }

    func testRecentCompletionIDsMoveSelectedItemToFrontAndStayBounded() {
        let existing = (0 ..< 25).map { "filePath:post-\($0).md" }

        let updated = EditorCompletionSupport.recentCompletionIDs(
            selecting: "filePath:post-10.md",
            existing: existing
        )

        XCTAssertEqual(updated.first, "filePath:post-10.md")
        XCTAssertEqual(updated.count, 20)
        XCTAssertEqual(updated.filter { $0 == "filePath:post-10.md" }.count, 1)
        XCTAssertFalse(updated.contains("filePath:post-20.md"))
    }

    func testRecentIDsRespectSmallLimitsAndOlderDuplicates() {
        for limit in [-1, 0, 1, 2, 3] {
            XCTAssertEqual(EditorCompletionSupport.recentCompletionIDs(
                selecting: "first", existing: ["second", "second", "first", "third"], limit: limit
            ), Array(["first", "second", "third"].prefix(max(0, limit))))
        }
    }
}

extension CompletionSupportTests {
    func testCoordinatorRequestsCompletionAfterMDXComponentTrigger() async {
        let textView = CompletionProbeTextView(frame: .zero)
        let source = "import Card from \"./Card\"\n\n"
        textView.text = source
        textView.textSelection = NSRange(location: source.utf16.count, length: 0)
        let coordinator = Self.makeCoordinator(fileKind: .mdx, textView: textView)

        let shouldChange = coordinator.textView(
            textView,
            shouldChangeTextIn: Self.insertionTextRange(in: textView),
            replacementString: "<"
        )

        XCTAssertFalse(shouldChange)
        let result = await XCTWaiter.fulfillment(of: [textView.requestedCompletion], timeout: 2)
        XCTAssertEqual(result, .completed)
    }

    func testTypingIntoAnOpenListRefreshesTheReplacementRange() async throws {
        let textView = CompletionProbeTextView(frame: .zero)
        let (coordinator, previous) = try await languageSuggestion(in: textView)
        textView.textDelegate = coordinator
        textView.shouldDimissCompletionOnSelectionChange = false
        textView.showingSuggestions = true
        textView.insertText("i", replacementRange: textView.selectedRange())

        let result = await XCTWaiter.fulfillment(of: [textView.requestedCompletion], timeout: 2)
        XCTAssertEqual(result, .completed)
        XCTAssertTrue(textView.showingSuggestions)
        coordinator.textView(textView, insertCompletionItem: previous)
        XCTAssertEqual(Self.text(in: textView), "```swi")
        XCTAssertTrue(coordinator.recentCompletionIDs.isEmpty)

        let latest = try await languageRow("swift", in: textView, coordinator: coordinator)
        coordinator.textView(textView, insertCompletionItem: latest)
        XCTAssertEqual(Self.text(in: textView), "```swift")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 8, length: 0))
    }

    func testTypingWhileLoadingAndBeforeRefreshRunsUsesLastPrefix() async throws {
        let textView = CompletionProbeTextView(frame: .zero)
        let (coordinator, old) = try await languageSuggestion(in: textView)
        textView.textDelegate = coordinator
        let loading = Task { @MainActor in [Completion]() }
        coordinator.completionTask = loading
        textView.insertText("i", replacementRange: textView.selectedRange())
        XCTAssertTrue(loading.isCancelled)
        let pending = try XCTUnwrap(coordinator.completionTriggerTask)
        textView.insertText("f", replacementRange: textView.selectedRange())
        XCTAssertTrue(pending.isCancelled)
        coordinator.textView(textView, insertCompletionItem: old)
        XCTAssertEqual(Self.text(in: textView), "```swif")
        let result = await XCTWaiter.fulfillment(of: [textView.requestedCompletion], timeout: 2)
        XCTAssertEqual(result, .completed)
        let latest = try await languageRow("swift", in: textView, coordinator: coordinator)
        coordinator.textView(textView, insertCompletionItem: latest)
        XCTAssertEqual(Self.text(in: textView), "```swift")
    }

    func testQueuedTriggerCannotSurviveReplacementOrRevocation() async throws {
        let textView = CompletionProbeTextView(frame: .zero)
        let coordinator = Self.makeCoordinator(fileKind: .markdown, textView: textView)
        coordinator.requestCompletion(afterApplyingChangeIn: textView)
        let replaced = try XCTUnwrap(coordinator.completionTriggerTask)
        coordinator.assignWholeSource("another document", to: textView)
        XCTAssertTrue(replaced.isCancelled)
        coordinator.requestCompletion(afterApplyingChangeIn: textView)
        let revoked = try XCTUnwrap(coordinator.completionTriggerTask)
        coordinator.revokeInstalledDocumentBinding()
        await replaced.value
        await revoked.value
        XCTAssertTrue(revoked.isCancelled)
        XCTAssertEqual(textView.requestCount, 0)
    }

    func testReturningToOriginalCaretDoesNotReviveItem() async throws {
        let textView = STTextView(frame: .zero)
        let (coordinator, item) = try await languageSuggestion(in: textView)
        textView.textDelegate = coordinator
        textView.textSelection = NSRange(location: 2, length: 0)
        textView.textSelection = NSRange(location: 5, length: 0)
        coordinator.textView(textView, insertCompletionItem: item)
        XCTAssertEqual(Self.text(in: textView), "```sw")
        XCTAssertTrue(coordinator.recentCompletionIDs.isEmpty)
    }

    func testCoordinatorReturnsMDXComponentItemsInTagContext() async {
        let textView = STTextView(frame: .zero)
        let source = "import Card from \"./Card\"\n\n<"
        textView.text = source
        textView.textSelection = NSRange(location: source.utf16.count, length: 0)
        let coordinator = Self.makeCoordinator(fileKind: .mdx, textView: textView)
        coordinator.updateCompletionWorkspace(CompletionWorkspace(
            currentFilePath: "page.mdx",
            componentNames: ["Card"]
        ))

        let items = await coordinator.textView(
            textView,
            completionItemsAtLocation: Self.textLocation(in: textView)
        )

        let completions = items?.compactMap { ($0 as? MarkdownCompletionItem)?.completion } ?? []
        XCTAssertTrue(completions.contains { $0.label == "Card" && $0.kind == .component })
    }

    func testAcceptingAnOldItemCannotOverwriteASameLengthEdit() async throws {
        let textView = STTextView(frame: .zero)
        let (coordinator, item) = try await languageSuggestion(in: textView)
        textView.textDelegate = coordinator
        textView.insertText("js", replacementRange: NSRange(location: 3, length: 2))
        textView.textSelection = NSRange(location: 5, length: 0)
        coordinator.textView(textView, insertCompletionItem: item)
        XCTAssertEqual(Self.text(in: textView), "```js")
        XCTAssertTrue(coordinator.recentCompletionIDs.isEmpty)
    }

    func testReplacedSourceAndRevokedBindingRejectItemsWithAnIdenticalSelection() async throws {
        let textView = STTextView(frame: .zero)
        let (coordinator, item) = try await languageSuggestion(in: textView)
        coordinator.assignWholeSource("```js", to: textView)
        coordinator.textView(textView, insertCompletionItem: item)
        XCTAssertEqual(Self.text(in: textView), "```js")
        let latest = try await languageRow("jsx", in: textView, coordinator: coordinator)
        coordinator.revokeInstalledDocumentBinding()
        coordinator.textView(textView, insertCompletionItem: latest)
        XCTAssertEqual(Self.text(in: textView), "```js")
        XCTAssertTrue(coordinator.recentCompletionIDs.isEmpty)
    }

    func testItemCannotCrossViewsOrReplaceMarkedTextAtTheSameCaret() async throws {
        let textView = STTextView(frame: .zero)
        let (coordinator, item) = try await languageSuggestion(in: textView)
        let other = STTextView(frame: .zero)
        other.text = "```sw"
        other.textSelection = textView.selectedRange()
        coordinator.textView(other, insertCompletionItem: item)
        XCTAssertEqual(Self.text(in: other), "```sw")

        textView.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0),
                               replacementRange: NSRange(location: 4, length: 1))
        XCTAssertTrue(textView.hasMarkedText())
        XCTAssertEqual(textView.selectedRange(), other.selectedRange())
        coordinator.textView(textView, insertCompletionItem: item)
        XCTAssertEqual(Self.text(in: textView), "```sㄓ")
        XCTAssertTrue(textView.hasMarkedText())
        XCTAssertTrue(coordinator.recentCompletionIDs.isEmpty)
    }

    func testMovedCaretAndSupersededRequestsCannotUseOldItems() async throws {
        let textView = STTextView(frame: .zero)
        let (coordinator, item) = try await languageSuggestion(in: textView)
        textView.textSelection = NSRange(location: 2, length: 0)
        coordinator.textView(textView, insertCompletionItem: item)
        XCTAssertEqual(Self.text(in: textView), "```sw")
        textView.textSelection = NSRange(location: 5, length: 0)
        let latest = try await languageRow("swift", in: textView, coordinator: coordinator)
        coordinator.textView(textView, insertCompletionItem: item)
        XCTAssertEqual(Self.text(in: textView), "```sw")
        XCTAssertTrue(coordinator.recentCompletionIDs.isEmpty)
        coordinator.textView(textView, insertCompletionItem: latest)
        XCTAssertEqual(Self.text(in: textView), "```swift")
        XCTAssertEqual(coordinator.recentCompletionIDs, ["language:swift"])
    }

    private func languageSuggestion(in textView: STTextView) async throws
        -> (MarkdownTextViewCoordinator, any STCompletionItem)
    {
        textView.text = "```sw"
        textView.textSelection = NSRange(location: 5, length: 0)
        let coordinator = Self.makeCoordinator(fileKind: .markdown, textView: textView)
        return try await (coordinator, languageRow("swift", in: textView, coordinator: coordinator))
    }

    private func languageRow(
        _ name: String,
        in textView: STTextView,
        coordinator: MarkdownTextViewCoordinator
    ) async throws
        -> any STCompletionItem
    {
        let items = await coordinator.textView(textView, completionItemsAtLocation: Self.textLocation(in: textView))
        return try XCTUnwrap(items?.first { ($0 as? MarkdownCompletionItem)?.id == "language:\(name)" })
    }

    func testCoordinatorDoesNotReturnMDXComponentItemsInsideFencedCode() async {
        let textView = STTextView(frame: .zero)
        let source = """
        import Card from "./Card"

        ```tsx
        <
        ```
        """
        let cursor = source.range(of: "<").map { source[..<$0.upperBound].utf16.count } ?? source.utf16.count
        textView.text = source
        textView.textSelection = NSRange(location: cursor, length: 0)
        let coordinator = Self.makeCoordinator(fileKind: .mdx, textView: textView)
        coordinator.updateCompletionWorkspace(CompletionWorkspace(
            currentFilePath: "page.mdx",
            componentNames: ["Card"]
        ))

        let items = await coordinator.textView(
            textView,
            completionItemsAtLocation: Self.textLocation(in: textView)
        )

        XCTAssertNil(items)
        XCTAssertNil(coordinator.completionRequest)
    }

    private static func text(in textView: STTextView) -> String {
        MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
    }

    private static func makeCoordinator(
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

    private static func insertionTextRange(in textView: STTextView) -> NSTextRange {
        let contentManager = textView.textContentManager
        let documentStart = contentManager.documentRange.location
        let location = contentManager.location(
            documentStart,
            offsetBy: textView.selectedRange().location
        ) ?? contentManager.documentRange.endLocation
        return NSTextRange(location: location, end: location)!
    }

    private static func textLocation(in textView: STTextView) -> any NSTextLocation {
        insertionTextRange(in: textView).location
    }
}

@MainActor
final class CompletionProbeTextView: STTextView {
    let requestedCompletion = XCTestExpectation(description: "The editor requested completions")
    var requestCount = 0
    var showingSuggestions = false

    override var isCompletionActive: Bool {
        showingSuggestions
    }

    override func complete(_: Any?) {
        requestCount += 1
        requestedCompletion.fulfill()
    }

    override func cancelComplete(_ sender: Any?) {
        showingSuggestions = false
        super.cancelComplete(sender)
    }
}
