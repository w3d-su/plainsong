@testable import EditorKit
import Foundation
import MarkdownCore
import STTextView
import SwiftUI
import XCTest

@MainActor
final class EditingBehaviorsSupportTests: XCTestCase {
    func testCommandProxyRoutesPerformThroughAttachedHandler() {
        let textView = STTextView(frame: .zero)
        let proxy = EditorCommandProxy()
        var observedCommands: [MarkdownEditCommand] = []

        proxy.attach(
            to: textView,
            fileKind: .markdown,
            performCommand: { observedCommands.append($0) },
            performReplacement: { _ in false }
        )
        proxy.perform(.toggleCheckbox)
        proxy.detach(from: textView)
        proxy.perform(.formatTable)

        XCTAssertEqual(observedCommands, [.toggleCheckbox])
    }

    func testResponderActionUsesInvokedTextViewsCommandProxy() {
        let firstTextView = STTextView(frame: .zero)
        let secondTextView = STTextView(frame: .zero)
        let firstProxy = EditorCommandProxy()
        let secondProxy = EditorCommandProxy()
        var firstCommands: [MarkdownEditCommand] = []
        var secondCommands: [MarkdownEditCommand] = []

        firstProxy.attach(
            to: firstTextView,
            fileKind: .markdown,
            performCommand: { firstCommands.append($0) },
            performReplacement: { _ in false }
        )
        secondProxy.attach(
            to: secondTextView,
            fileKind: .markdown,
            performCommand: { secondCommands.append($0) },
            performReplacement: { _ in false }
        )

        firstTextView.plainsongPerformEditCommand(MarkdownEditCommandBox(.format(.bold)))
        secondTextView.plainsongPerformEditCommand(MarkdownEditCommandBox(.format(.bold)))

        XCTAssertEqual(firstCommands, [.format(.bold)])
        XCTAssertEqual(secondCommands, [.format(.bold)])
    }

    func testApplyCommandHonorsSharedEditingGuard() {
        let textView = STTextView(frame: .zero)
        textView.text = "word"
        textView.textSelection = NSRange(location: 0, length: 4)
        let editingGuard = EditingBehaviorGuard()
        editingGuard.isApplying = true

        EditingBehaviorsSupport.applyCommand(.format(.bold), to: textView, editingGuard: editingGuard)

        XCTAssertEqual(Self.text(in: textView), "word")
        XCTAssertTrue(editingGuard.isApplying)

        editingGuard.isApplying = false
        textView.textSelection = NSRange(location: 0, length: 4)
        EditingBehaviorsSupport.applyCommand(.format(.bold), to: textView, editingGuard: editingGuard)

        XCTAssertFalse(editingGuard.isApplying)
        XCTAssertEqual(Self.text(in: textView), "**word**")
    }

    func testRepeatedTabAtTableEdgesDoesNotReplaceSelectedCell() {
        let source = "中文|日本語\n---|---\n韓國|👍🏽尾"
        let textView = STTextView(frame: .zero)
        let delegate = ReentrantEditingBehaviorDelegate(fileKind: .markdown)
        textView.textDelegate = delegate
        for (key, start, edge) in [("\t", "韓國", "👍🏽尾"), ("\u{19}", "日本語", "中文")] {
            textView.text = source
            textView.textSelection = (source as NSString).range(of: start)
            for _ in 0 ..< 2 {
                textView.insertText(key, replacementRange: textView.selectedRange())
                XCTAssertEqual(Self.text(in: textView), source)
                XCTAssertEqual(textView.selectedRange(), (source as NSString).range(of: edge))
            }
            XCTAssertFalse(delegate.editingGuard.isApplying)
        }
    }

    func testAutoPairInsertionSurvivesSynchronousDelegateReentry() {
        let textView = STTextView(frame: .zero)
        let delegate = ReentrantEditingBehaviorDelegate(fileKind: .markdown)
        textView.textDelegate = delegate
        textView.text = ""
        textView.textSelection = NSRange(location: 0, length: 0)

        textView.insertText("(", replacementRange: textView.selectedRange())

        XCTAssertEqual(Self.text(in: textView), "()")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 1, length: 0))
        XCTAssertFalse(delegate.editingGuard.isApplying)
    }

    func testMenuCommandSurvivesSynchronousDelegateReentry() {
        let textView = STTextView(frame: .zero)
        let delegate = ReentrantEditingBehaviorDelegate(fileKind: .markdown)
        textView.textDelegate = delegate
        textView.text = "word"
        textView.textSelection = NSRange(location: 0, length: 4)

        EditingBehaviorsSupport.applyCommand(.format(.bold), to: textView, editingGuard: delegate.editingGuard)

        XCTAssertEqual(Self.text(in: textView), "**word**")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 2, length: 4))
        XCTAssertFalse(delegate.editingGuard.isApplying)
    }

    func testMarkedTextCompositionNoOpsThroughEditingBehaviorPath() throws {
        let textView = STTextView(frame: .zero)
        textView.text = ""
        textView.textSelection = NSRange(location: 0, length: 0)
        textView.setMarkedText(
            "ㄓ",
            selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText())
        let textBeforeBehavior = Self.text(in: textView)
        let selectedRange = textView.selectedRange()
        let affectedRange = try XCTUnwrap(NSTextRange(selectedRange, in: textView.textContentManager))
        let editingGuard = EditingBehaviorGuard()

        let shouldAllowNativeInput = EditingBehaviorsSupport.handleProposedChange(
            in: textView,
            affectedRange: affectedRange,
            replacementString: "(",
            fileKind: .markdown,
            editingGuard: editingGuard
        )

        XCTAssertTrue(shouldAllowNativeInput)
        XCTAssertTrue(textView.hasMarkedText())
        XCTAssertEqual(Self.text(in: textView), textBeforeBehavior)
    }

    func testURLPasteOverSelectionInsertsMarkdownLinkThroughPasteHandler() {
        let (textView, coordinator) = makeInterceptingTextView(
            text: "Read more",
            selection: NSRange(location: 0, length: 4)
        )
        defer { coordinator.detachPasteAndDragHandlers(from: textView) }
        let pasteboard = Self.uniquePasteboard()
        pasteboard.setString("https://example.com", forType: .string)

        XCTAssertEqual(textView.pasteHandler?(textView, pasteboard), true)

        XCTAssertEqual(Self.text(in: textView), "[Read](https://example.com) more")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 27, length: 0))
    }

    func testURLPasteKeepsAnUnmatchedParenthesisInsideTheLinkAndPlacesCaretAfterIt() {
        let (textView, coordinator) = makeInterceptingTextView(
            text: "讀🧪 more",
            selection: NSRange(location: 0, length: 3)
        )
        defer { coordinator.detachPasteAndDragHandlers(from: textView) }
        let pasteboard = Self.uniquePasteboard()
        pasteboard.setString("https://example.com/x)y?q=1", forType: .string)
        XCTAssertEqual(textView.pasteHandler?(textView, pasteboard), true)
        let link = "[讀🧪](<https://example.com/x)y?q=1>)"
        XCTAssertEqual(Self.text(in: textView), link + " more")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: link.utf16.count, length: 0))
    }

    func testMultilineURLPasteFallsThroughToNativePaste() {
        let (textView, coordinator) = makeInterceptingTextView(
            text: "Read more",
            selection: NSRange(location: 0, length: 4)
        )
        defer { coordinator.detachPasteAndDragHandlers(from: textView) }
        let pasteboard = Self.uniquePasteboard()
        pasteboard.setString("https://example.com\nhttps://example.org", forType: .string)

        XCTAssertEqual(textView.pasteHandler?(textView, pasteboard), false)
        XCTAssertEqual(Self.text(in: textView), "Read more")
    }

    func testMarkedTextCompositionNoOpsThroughPasteHandler() {
        let (textView, coordinator) = makeInterceptingTextView(
            text: "Read more",
            selection: NSRange(location: 0, length: 4)
        )
        defer { coordinator.detachPasteAndDragHandlers(from: textView) }
        textView.setMarkedText(
            "ㄓ",
            selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        let pasteboard = Self.uniquePasteboard()
        pasteboard.setString("https://example.com", forType: .string)

        XCTAssertEqual(textView.pasteHandler?(textView, pasteboard), false)
        XCTAssertTrue(textView.hasMarkedText())
    }

    func testClipboardImagePasteUsesAssetInserterAndMarkdownImageBuilder() async throws {
        let inserter: EditorImageAssetInserter = { assets in
            XCTAssertEqual(assets, [.data(Data([1, 2, 3]), suggestedFilename: "image.png")])
            return EditorImageAssetInsertion(relativePaths: ["assets/image.png"])
        }
        let (textView, coordinator) = makeInterceptingTextView(
            text: "Before ",
            selection: NSRange(location: 7, length: 0),
            imageAssetInserter: inserter
        )
        defer { coordinator.detachPasteAndDragHandlers(from: textView) }
        let pasteboard = Self.uniquePasteboard()
        pasteboard.setData(Data([1, 2, 3]), forType: .png)

        XCTAssertEqual(textView.pasteHandler?(textView, pasteboard), true)

        try await waitForText(in: textView, toEqual: "Before ![](assets/image.png)")
    }

    func testPDFPasteboardUsesAppKitImageFallback() {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 8, height: 8))
        let board = Self.uniquePasteboard()
        defer { board.releaseGlobally() }
        board.declareTypes([.pdf], owner: nil)
        board.setData(view.dataWithPDF(inside: view.bounds), forType: .pdf)
        guard case let .tiff(data, _) = MarkdownSTTextView.imageAssets(from: board).first else {
            return XCTFail("Expected the PDF bitmap representation")
        }
        XCTAssertNotNil(NSBitmapImageRep(data: data))
    }

    func testMalformedTIFFWithPlainTextFallsThroughToNativePaste() {
        let board = Self.uniquePasteboard()
        defer { board.releaseGlobally() }
        board.declareTypes([.tiff, .string], owner: nil)
        board.setData(Data([1]), forType: .tiff)
        board.setString("plain text", forType: .string)
        XCTAssertTrue(MarkdownSTTextView.imageAssets(from: board).isEmpty)
    }

    func testImageFileDropUsesAssetInserterAndMarkdownImageBuilder() async throws {
        let droppedURL = URL(fileURLWithPath: "/tmp/hero.png")
        let inserter: EditorImageAssetInserter = { assets in
            XCTAssertEqual(assets, [.file(droppedURL)])
            return EditorImageAssetInsertion(relativePaths: ["assets/hero.png"])
        }
        let (textView, coordinator) = makeInterceptingTextView(
            text: "Before ",
            selection: NSRange(location: 7, length: 0),
            imageAssetInserter: inserter
        )
        defer { coordinator.detachPasteAndDragHandlers(from: textView) }

        XCTAssertEqual(textView.imageFileDropHandler?(textView, [droppedURL]), true)

        try await waitForText(in: textView, toEqual: "Before ![](assets/hero.png)")
    }

    func testDelayedImagePasteAbortsWhenEditorTextChangesBeforeInserterReturns() async throws {
        var discardCount = 0
        var interruptedCount = 0
        let inserter: EditorImageAssetInserter = { _ in
            try? await Task.sleep(nanoseconds: 50_000_000)
            return EditorImageAssetInsertion(
                relativePaths: ["assets/image.png"],
                onDocumentChanged: { interruptedCount += 1 },
                discard: {
                    discardCount += 1
                }
            )
        }
        let (textView, coordinator) = makeInterceptingTextView(
            text: "Before ",
            selection: NSRange(location: 7, length: 0),
            imageAssetInserter: inserter
        )
        defer { coordinator.detachPasteAndDragHandlers(from: textView) }
        let pasteboard = Self.uniquePasteboard()
        pasteboard.setData(Data([1, 2, 3]), forType: .png)

        XCTAssertEqual(textView.pasteHandler?(textView, pasteboard), true)
        textView.insertText("X", replacementRange: NSRange(location: 0, length: 0))

        try await waitForCondition("delayed image paste cleanup") {
            discardCount == 1
        }
        XCTAssertEqual(Self.text(in: textView), "XBefore ")
        XCTAssertEqual(discardCount, 1)
        XCTAssertEqual(interruptedCount, 1)
    }

    func testDelayedImageDropAbortsWhenEditorContextChangesBeforeInserterReturns() async throws {
        let droppedURL = URL(fileURLWithPath: "/tmp/hero.png")
        var discardCount = 0
        let inserter: EditorImageAssetInserter = { _ in
            try? await Task.sleep(nanoseconds: 50_000_000)
            return EditorImageAssetInsertion(
                relativePaths: ["assets/hero.png"],
                discard: {
                    discardCount += 1
                }
            )
        }
        let (textView, coordinator) = makeInterceptingTextView(
            text: "Before ",
            selection: NSRange(location: 7, length: 0),
            imageAssetInserter: inserter,
            imageAssetContextID: "file-a"
        )
        defer { coordinator.detachPasteAndDragHandlers(from: textView) }

        XCTAssertEqual(textView.imageFileDropHandler?(textView, [droppedURL]), true)
        coordinator.updateImageAssetContextID("file-b")

        try await waitForCondition("delayed image drop cleanup") {
            discardCount == 1
        }
        XCTAssertEqual(Self.text(in: textView), "Before ")
        XCTAssertEqual(discardCount, 1)
    }

    func testPlainTypingHotPathOnLargeFixtureStaysUnderFrameBudget() throws {
        try assertLargeFixtureHotPath(
            replacementString: "a",
            expectedNativeInput: true,
            iterations: 200
        )
    }

    func testMarkdownTriggerHotPathOnLargeFixtureStaysUnderFrameBudget() throws {
        try assertLargeFixtureHotPath(
            replacementString: "\n",
            expectedNativeInput: true,
            iterations: 200
        )
        try assertLargeFixtureHotPath(
            replacementString: "(",
            expectedNativeInput: false,
            iterations: 50
        )
    }

    func testMDXTriggerHotPathOnLargeFixtureStaysUnderFrameBudget() throws {
        let mdxPrefix = """
        import Hero from "./Hero"

        """
        try assertLargeFixtureHotPath(
            replacementString: "a",
            expectedNativeInput: true,
            iterations: 200,
            fileKind: .mdx,
            fixturePrefix: mdxPrefix
        )
        try assertLargeFixtureHotPath(
            replacementString: "<",
            expectedNativeInput: false,
            iterations: 50,
            fileKind: .mdx,
            fixturePrefix: mdxPrefix
        )
    }
}

@MainActor
private extension EditingBehaviorsSupportTests {
    func assertLargeFixtureHotPath(
        replacementString: String,
        expectedNativeInput: Bool,
        iterations: Int,
        fileKind: FileKind = .markdown,
        fixturePrefix: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let fixtureText = try String(contentsOf: Self.repoRoot.appending(path: "Fixtures/large-1mb.md"))
        let result = try EditorPerformanceProbe.measureTypingHotPath(
            fixtureText: fixtureText,
            fileKind: fileKind,
            replacementString: replacementString,
            expectedNativeInput: expectedNativeInput,
            iterations: iterations,
            fixturePrefix: fixturePrefix
        )

        print(String(
            format: "large-1mb.md %@ trigger '%@' hot path max: %.3f ms",
            fileKind == .mdx ? "mdx" : "markdown",
            replacementString == "\n" ? "\\n" : replacementString,
            result.maxLatencyMilliseconds
        ))
        XCTAssertEqual(result.nativeInputMismatches, 0, file: file, line: line)
        assertPerformanceBudget(
            result.maxLatencyMilliseconds,
            lessThanOrEqualTo: 16,
            metric: "large-1mb.md '\(replacementString == "\n" ? "\\n" : replacementString)' typing hot path",
            file: file,
            line: line
        )
    }

    static func text(in textView: STTextView) -> String {
        MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
    }

    func makeInterceptingTextView(
        text: String,
        selection: NSRange,
        imageAssetInserter: EditorImageAssetInserter? = nil,
        imageAssetContextID: String? = nil
    ) -> (MarkdownSTTextView, MarkdownTextViewCoordinator) {
        let textView = MarkdownSTTextView(frame: .zero)
        let coordinator = MarkdownTextViewCoordinator(
            text: .constant(text),
            selection: .constant(selection)
        )
        textView.textDelegate = coordinator
        textView.text = text
        textView.textSelection = selection
        coordinator.updateImageAssetInserter(imageAssetInserter)
        coordinator.updateImageAssetContextID(imageAssetContextID)
        coordinator.attachPasteAndDragHandlers(to: textView)
        return (textView, coordinator)
    }

    static func uniquePasteboard() -> NSPasteboard {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("PlainsongTests.\(UUID().uuidString)"))
        pasteboard.clearContents()
        return pasteboard
    }

    func waitForText(in textView: STTextView, toEqual expected: String) async throws {
        for _ in 0 ..< 20 {
            if Self.text(in: textView) == expected {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(Self.text(in: textView), expected)
    }

    func waitForCondition(
        _ description: String,
        condition: @MainActor () -> Bool
    ) async throws {
        for _ in 0 ..< 100 {
            if condition() {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for \(description)")
    }

    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}

@MainActor
private final class ReentrantEditingBehaviorDelegate: @preconcurrency STTextViewDelegate {
    let fileKind: FileKind
    let editingGuard = EditingBehaviorGuard()

    init(fileKind: FileKind) {
        self.fileKind = fileKind
    }

    func textView(
        _ textView: STTextView,
        shouldChangeTextIn affectedCharRange: NSTextRange,
        replacementString: String?
    ) -> Bool {
        EditingBehaviorsSupport.handleProposedChange(
            in: textView,
            affectedRange: affectedCharRange,
            replacementString: replacementString,
            fileKind: fileKind,
            editingGuard: editingGuard
        )
    }
}
