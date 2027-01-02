import AppKit
@testable import EditorKit
import MarkdownCore
import os
import STTextView
import SwiftUI
import XCTest

@MainActor
final class EditorKitAuditRegressionTests: XCTestCase {
    // MARK: - Bug 1 [CRIT]: Viewport-straddling syntax tokens clip cleanly without crashing

    func testViewportStraddlingTokenClipsWithoutNegativeLocationOrDrop() {
        let source = "```swift\nlet value = 42\nlet second = 99\n```"
        let fullLength = (source as NSString).length
        let token = MarkdownSyntaxToken(kind: .codeBlock, range: NSRange(location: 0, length: fullLength))
        let visibleRange = NSRange(location: 9, length: 14)

        let runs = MarkdownSyntaxHighlighter.buildRuns(
            length: visibleRange.length,
            rangeLocation: visibleRange.location,
            tokens: [token],
            foldPlan: nil
        )

        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs[0].range, NSRange(location: 0, length: visibleRange.length))
        XCTAssertEqual(runs[0].style.foreground, .code)
        XCTAssertEqual(runs[0].style.background, .code)
    }

    // MARK: - Bug 2 [CRIT]: Multiline fold & image spans preserve line terminators

    func testMultilineFoldAndImagePreserveLineTerminators() throws {
        let storage = NSTextStorage(string: "[a\nb](url)\n")
        let full = NSRange(location: 0, length: storage.length)
        storage.addAttribute(WYSIWYGInlineFoldPresentation.foldedDelimiterAttribute, value: true, range: full)
        let contentStorage = NSTextContentStorage()
        contentStorage.textStorage = storage
        let delegate = WYSIWYGZeroWidthTextContentStorageDelegate()

        let paragraph = try XCTUnwrap(delegate.textContentStorage(contentStorage, textParagraphWith: full))
        let projected = paragraph.attributedString.string as NSString
        XCTAssertEqual(projected.length, storage.length)
        XCTAssertEqual(projected.character(at: 2), 0x000A, "Interior newline must never be replaced by U+200B")
        XCTAssertEqual(projected.character(at: 10), 0x000A, "Trailing newline must never be replaced by U+200B")

        // Multiline image marker spanning a newline must skip projection rather than erasing \n.
        let imageStorage = NSTextStorage(string: "![alt\nline](a.png)")
        let imgRange = NSRange(location: 0, length: imageStorage.length)
        let marker = WYSIWYGImagePresentationMarker(
            generation: 1, sourceRange: imgRange, source: "a.png",
            altText: "alt", canvasSize: NSSize(width: 100, height: 66), outcome: nil
        )
        imageStorage.addAttribute(WYSIWYGImagePresentationMarker.attribute, value: marker, range: imgRange)
        contentStorage.textStorage = imageStorage
        delegate.imagePresentationGeneration = 1
        let imageParagraph = try XCTUnwrap(delegate.textContentStorage(contentStorage, textParagraphWith: imgRange))
        XCTAssertEqual(imageParagraph.attributedString.string, "![alt\nline](a.png)")
    }

    /// The image stays visible as text, so a click in it must leave the caret where it lands.
    func testACaretInAnImageOverTwoLinesStaysInPlace() throws {
        let source = "![one](a.png)\n\n![two\nlines](b.png)\n"
        let textView = MarkdownSTTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        _ = textView.setWYSIWYGZeroWidthFoldingEnabled(true)
        textView.text = source
        let controller = WYSIWYGImagePresentationController(), end = NSRange(location: source.utf16.count, length: 0)
        let config = EditorImageThumbnailConfiguration(
            loader: DummyThumbnailLoader(), rootURL: URL(fileURLWithPath: "/tmp"), documentDirectoryRelativePath: ""
        )
        controller.updateConfiguration(
            config, documentIdentity: EditorDocumentIdentity(rawValue: "doc"),
            isPresentationEnabled: true, in: textView
        )
        let plan = try MarkdownSyntaxParser().foldPlan(
            in: source, fileKind: .markdown, visibleRange: NSRange(location: 0, length: end.location), selection: end
        )
        XCTAssertEqual(plan.imageRegions.count, 2)
        controller.apply(foldPlan: plan, source: source, selection: end, forceReapply: false, in: textView)

        XCTAssertEqual(textView.wysiwygSnappedCaretOffset(4, preferring: .nearest), 0)
        for offset in [18, 24] {
            XCTAssertEqual(textView.wysiwygSnappedCaretOffset(offset, preferring: .nearest), offset)
        }
    }

    // MARK: - Bug 3 [HIGH]: Same-length middle edit with identical 64-char ends invalidates image generation

    func testSameLengthMiddleEditInvalidatesImageGeneration() throws {
        let textView = MarkdownSTTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        _ = textView.setWYSIWYGZeroWidthFoldingEnabled(true)
        let prefix = String(repeating: "a", count: 80)
        let suffix = String(repeating: "z", count: 80)
        let initial = prefix + "![one](a.png)" + suffix
        textView.text = initial
        let controller = WYSIWYGImagePresentationController()
        let config = EditorImageThumbnailConfiguration(
            loader: DummyThumbnailLoader(), rootURL: URL(fileURLWithPath: "/tmp"),
            documentDirectoryRelativePath: ""
        )
        controller.updateConfiguration(
            config, documentIdentity: EditorDocumentIdentity(rawValue: "doc"),
            isPresentationEnabled: true, in: textView
        )
        let parser = try MarkdownSyntaxParser()
        let fullRange = NSRange(location: 0, length: (initial as NSString).length)
        let plan = parser.foldPlan(
            in: initial, fileKind: .markdown, visibleRange: fullRange, selection: NSRange(location: 0, length: 0)
        )
        XCTAssertEqual(plan.imageRegions.count, 1)
        controller.apply(
            foldPlan: plan, source: initial, selection: NSRange(location: 0, length: 0),
            forceReapply: false, in: textView
        )
        let genBefore = textView.wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration
        XCTAssertNotNil(genBefore)

        // Same length, identical first & last 80 chars, edited in middle.
        textView.text = prefix + "![two](b.png)" + suffix
        controller.documentTextDidChange(in: textView)
        XCTAssertNil(textView.wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration)
    }

    // MARK: - Bug 4 [HIGH]: Emoji shortcode scan ignores URLs, timestamps, and CSS colons

    func testEmojiShortcodePrefixIgnoresURLsTimestampsAndCSS() {
        let textView = STTextView(frame: .zero)
        for sample in ["https://example.com", "12:30", "display:flex", "foo:bar"] {
            textView.text = sample
            let end = NSRange(location: (sample as NSString).length, length: 0)
            XCTAssertNil(
                EditorCompletionSupport.emojiShortcodePrefixBeforeSelection(in: textView, selection: end),
                "Unexpected shortcode prefix for \(sample)"
            )
        }
        for valid in [":sm", "hello :rocket", "\n:+1", "你好:sm", "，:sm", "(:sm", "**:sm", "| a |:sm"] {
            textView.text = valid
            let end = NSRange(location: (valid as NSString).length, length: 0)
            XCTAssertNotNil(
                EditorCompletionSupport.emojiShortcodePrefixBeforeSelection(in: textView, selection: end),
                "Expected shortcode prefix for \(valid)"
            )
        }
    }

    /// The editor and the completion engine have to agree on where a shortcode can start.
    func testTypingAShortcodeAfterChineseOrPunctuationAsksForCompletions() {
        func asksForCompletions(typing text: String) -> Bool {
            let textView = CompletionProbeTextView(frame: .zero)
            let coordinator = MarkdownTextViewCoordinator(
                text: .constant(""), selection: .constant(NSRange(location: 0, length: 0))
            )
            textView.textDelegate = coordinator
            for key in text {
                textView.insertText(String(key), replacementRange: textView.selectedRange())
            }
            defer { coordinator.cancelCompletionRequest(in: textView) }
            return withExtendedLifetime(coordinator) { coordinator.completionTriggerTask != nil }
        }
        for text in ["a :sm", "你好:sm", "，:sm", "|:sm"] {
            XCTAssertTrue(asksForCompletions(typing: text), text)
        }
        for text in ["key:sm", "12:30", "你好 sm"] {
            XCTAssertFalse(asksForCompletions(typing: text), text)
        }
    }

    // MARK: - Bug 5 [HIGH]: Direct NSTextStorage same-length newline edit keeps line index in sync

    func testDirectTextStorageSameLengthNewlineEditUpdatesLineIndex() throws {
        let textView = MarkdownSTTextView(frame: .zero)
        textView.text = "abcde"
        XCTAssertEqual(textView.lineIndexCache.currentIndex().lineCount, 1)

        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: textView))
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 2, length: 1), with: "\n")
        storage.endEditing()

        let index = textView.lineIndexCache.currentIndex()
        XCTAssertEqual(index.lineCount, 2)
        XCTAssertEqual(index.oneBasedLine(containingUTF16Offset: 3), 2)
    }

    // MARK: - Bug 6 [HIGH]: Exact literal UTF-16 discarded replacement check rejects canonical equivalence

    func testDiscardedMarkedTextCheckUsesLiteralUTF16Matching() {
        // NFD "e\u{0301}" (2 UTF-16 units) vs NFC "\u{00E9}" (1 UTF-16 unit)
        let fullText = "e\u{0301}zh"
        let currentText = "\u{00E9} "
        let result = MarkdownSTTextView.discardedReplacementLength(
            currentText: currentText,
            fullText: fullText,
            markedRange: NSRange(location: 2, length: 2),
            strayReplacements: [" "]
        )
        XCTAssertNil(result)
    }

    // MARK: - Bug 8 [HIGH]: Nested bold and italic preserve both traits

    func testNestedBoldAndItalicPreserveCombinedTraits() {
        let text = "**a *b* c**"
        let tokens = [
            MarkdownSyntaxToken(kind: .strong, range: NSRange(location: 0, length: 11)),
            MarkdownSyntaxToken(kind: .emphasis, range: NSRange(location: 4, length: 3)),
        ]
        let runs = MarkdownSyntaxHighlighter.buildRuns(
            length: (text as NSString).length, rangeLocation: 0, tokens: tokens, foldPlan: nil
        )
        let inner = runs.first { $0.range == NSRange(location: 4, length: 3) }
        XCTAssertEqual(inner?.style.isBold, true)
        XCTAssertEqual(inner?.style.isItalic, true)

        // Reverse order: outer emphasis containing inner strong.
        let reversedTokens = [
            MarkdownSyntaxToken(kind: .emphasis, range: NSRange(location: 0, length: 11)),
            MarkdownSyntaxToken(kind: .strong, range: NSRange(location: 4, length: 3)),
        ]
        let reversedRuns = MarkdownSyntaxHighlighter.buildRuns(
            length: (text as NSString).length, rangeLocation: 0, tokens: reversedTokens, foldPlan: nil
        )
        let reversedInner = reversedRuns.first { $0.range == NSRange(location: 4, length: 3) }
        XCTAssertEqual(reversedInner?.style.isBold, true)
        XCTAssertEqual(reversedInner?.style.isItalic, true)
    }

    // MARK: - Bug 9 [HIGH]: Surrogate-pair boundary alignment never splits emoji

    func testSurrogateAlignedRangeNeverSplitsSurrogatePair() {
        let text = "a😀b" as NSString // UTF-16: [0:'a', 1:high, 2:low, 3:'b']
        let splitStart = MarkdownSyntaxHighlighter.surrogateAlignedRange(NSRange(location: 2, length: 2), in: text)
        XCTAssertEqual(splitStart, NSRange(location: 1, length: 3))

        let splitEnd = MarkdownSyntaxHighlighter.surrogateAlignedRange(NSRange(location: 0, length: 2), in: text)
        XCTAssertEqual(splitEnd, NSRange(location: 0, length: 3))
    }

    // MARK: - Bug 10 & 11 [HIGH]: Clamped batch selection undo & thread-safe NotificationToken

    func testBatchSelectionUndoClampsOutOfRangeSelectionAndTokenCancelsSafely() throws {
        let textView = STTextView(frame: .zero)
        textView.text = "short"
        let manager = try XCTUnwrap(textView.undoManager)
        manager.beginUndoGrouping()
        EditorReplaceBatchSelectionUndo(textView: textView).register(
            priorSelection: NSRange(location: 999, length: 10),
            postSelection: NSRange(location: 0, length: 0)
        )
        manager.endUndoGrouping()
        manager.undo()
        XCTAssertLessThanOrEqual(NSMaxRange(textView.selectedRange()), 5)

        let token = NotificationToken()
        let fired = OSAllocatedUnfairLock(initialState: 0)
        let name = Notification.Name("EditorKitAuditRegressionTests.token")
        token.set(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
            fired.withLock { $0 += 1 }
        })
        NotificationCenter.default.post(name: name, object: nil)
        XCTAssertEqual(fired.withLock { $0 }, 1)
        token.cancel()
        NotificationCenter.default.post(name: name, object: nil)
        XCTAssertEqual(fired.withLock { $0 }, 1)
    }

    // MARK: - Bug 14 [MED]: Detaching window cancels pending selectionColorRefresh

    func testRemoveSelectionColorObserverCancelsPendingRefreshTask() {
        let textView = MarkdownSTTextView(frame: .zero)
        textView.editorSelectionColor = .systemBlue
        XCTAssertNotNil(textView.selectionColorRefresh)
        textView.removeEditorSelectionColorObserver()
        XCTAssertNil(textView.selectionColorRefresh)
    }

    // MARK: - Bug 15 [MED]: Anonymous cached dynamic colors avoid global NSColor name table leaks

    func testCustomThemeDynamicColorsAreAnonymousAndCached() {
        let first = EditorThemeDynamicColor.resolving(
            lightHex: "#112233", darkHex: "#DDEEFF", darkPaletteOmitted: false, builtIn: .textColor
        )
        let second = EditorThemeDynamicColor.resolving(
            lightHex: "#112233", darkHex: "#DDEEFF", darkPaletteOmitted: false, builtIn: .textColor
        )
        XCTAssertTrue(first === second)
        XCTAssertFalse(first.description.contains("plainsong.customTheme"))
    }

    // MARK: - Bug 16 [MED]: Weak-keyed command registry drops deallocated text views

    func testCommandRegistryDoesNotRetainTextView() {
        weak var weakView: STTextView?
        let proxy = EditorCommandProxy()
        autoreleasepool {
            let textView = STTextView(frame: .zero)
            weakView = textView
            proxy.attach(to: textView, fileKind: .markdown) { _ in }
        }
        XCTAssertNil(weakView)
    }

    // MARK: - Bug 17 [MED]: CJK-safe bold in tables & hanging space & Replace guard

    func testTableHeaderEmboldenUsesCJKSafeFontAndTrailingGetsHangingSpace() throws {
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let attributed = NSMutableAttributedString(string: "標題", attributes: [.font: font])
        WYSIWYGTableRowPresentationMarker.embolden(attributed, in: NSRange(location: 0, length: 2))
        let boldFont = try XCTUnwrap(attributed.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(boldFont.fontDescriptor.symbolicTraits.contains(.bold))

        let storage = NSTextStorage(string: "| a | b |")
        let marker = WYSIWYGTableRowPresentationMarker(
            generation: 1,
            rowRange: NSRange(location: 0, length: 9),
            kind: .body,
            contentRanges: [NSRange(location: 2, length: 1), NSRange(location: 6, length: 1)],
            tabOffsets: [0, 4],
            paragraphStyle: NSParagraphStyle.default
        )
        storage.addAttribute(
            WYSIWYGTableRowPresentationMarker.attribute,
            value: marker,
            range: NSRange(location: 0, length: 9)
        )
        let contentStorage = NSTextContentStorage()
        contentStorage.textStorage = storage
        let delegate = WYSIWYGZeroWidthTextContentStorageDelegate()
        delegate.tablePresentationGeneration = 1
        let paragraph = try XCTUnwrap(delegate.textContentStorage(
            contentStorage,
            textParagraphWith: NSRange(location: 0, length: 9)
        ))
        let hangingFont = try XCTUnwrap(paragraph.attributedString.attribute(
            .font,
            at: 8,
            effectiveRange: nil
        ) as? NSFont)
        XCTAssertEqual(hangingFont.pointSize, WYSIWYGLineEndHangingSpace.fontSize, accuracy: 0.001)
    }

    // MARK: - Bug 7 [HIGH]: Font updates apply before highlight runs so bold/heading fonts survive

    func testFontChangeAppliesBeforeHighlightedText() throws {
        let scrollView = MarkdownSTTextView.scrollableTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let textView = try XCTUnwrap(scrollView.documentView as? MarkdownSTTextView)
        var text = "# Heading"
        var selection: NSRange?
        let menlo = MarkdownSyntaxHighlighter.editorFont(named: "Menlo", size: 16)
        let coordinator = MarkdownTextViewCoordinator(
            text: Binding(get: { text }, set: { text = $0 }),
            selection: Binding(get: { selection }, set: { selection = $0 })
        )
        textView.text = text
        textView.textDelegate = coordinator
        let result = MarkdownSyntaxHighlighter(theme: .standard, baseFont: menlo).highlight(
            text, fileKind: .markdown, visibleRange: NSRange(location: 0, length: 9)
        )
        let representable = MarkdownTextView(
            text: Binding(get: { text }, set: { text = $0 }),
            styledText: HighlightedText(revision: 1, result: result),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            showsLineNumbers: false,
            font: menlo
        )
        representable.updateRepresentedTextView(scrollView, coordinator: coordinator)

        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: textView))
        let headingFont = try XCTUnwrap(storage.attribute(.font, at: 2, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(textView.font.fontName, menlo.fontName)
        XCTAssertEqual(textView.font.pointSize, 16, accuracy: 0.01)
        XCTAssertGreaterThan(headingFont.pointSize, 16, "Heading highlight font must survive font update")
    }

    // MARK: - Bug 18 [MED]: Completion insertion clamps selection safely

    func testCompletionInsertClampsOvershootingRange() throws {
        let textView = STTextView(frame: .zero)
        textView.text = "hi"
        let guardFlag = EditingBehaviorGuard()
        let completion = Completion(
            id: "test", label: "smile", insertText: "😄", detail: nil,
            kind: .emoji, replacementRange: NSRange(location: 0, length: 99)
        )
        EditorCompletionSupport.insert(completion, into: textView, editingGuard: guardFlag)
        XCTAssertEqual(textView.text, "😄")
        XCTAssertLessThanOrEqual(
            NSMaxRange(textView.selectedRange()),
            try (XCTUnwrap(textView.text) as NSString).length
        )
    }

    // MARK: - Bug 19 [MED]: GlassLayerTree.setAnimated(false) clears paused state cleanly

    func testGlassLayerTreeSetAnimatedFalseResetsPausedSpeed() {
        let tree = GlassLayerTree(palette: GlassPalette.palette(for: .glacier, variant: .light))
        tree.layout(bounds: CGRect(x: 0, y: 0, width: 200, height: 200), contentsScale: 2)
        tree.setAnimated(true)
        tree.setPaused(true)
        XCTAssertTrue(tree.isPaused)
        XCTAssertEqual(tree.root.speed, 0)
        tree.setAnimated(false)
        XCTAssertFalse(tree.isPaused)
        XCTAssertEqual(tree.root.speed, 1)
    }

    // MARK: - Bug 21 [MED]: FindController uses exact UTF-16 comparison for canonical variants

    func testFindControllerDistinguishesNFDAndNFCSourceUpdates() {
        let controller = EditorFindController(documentBinding: EditorFindDocumentBinding(
            identity: EditorDocumentIdentity(rawValue: "doc"), text: "e\u{0301}", revision: 1
        ))
        controller.debounceNanoseconds = 0
        let genBefore = controller.queryGeneration
        controller.documentTextDidChange(text: "\u{00E9}", revision: 1)
        XCTAssertNotEqual(controller.queryGeneration, genBefore)
        XCTAssertEqual(controller.documentBinding.text, "\u{00E9}")
    }

    // MARK: - Bug 23 [MED]: shouldChangeTextIn short-circuits when coordinator.isUpdating

    func testShouldChangeTextInReturnsTrueImmediatelyWhenUpdating() throws {
        let coordinator = MarkdownTextViewCoordinator(text: .constant(""), selection: .constant(nil))
        let textView = MarkdownSTTextView(frame: .zero)
        textView.text = "hello"
        coordinator.isUpdating = true
        let range = try XCTUnwrap(NSTextRange(NSRange(location: 0, length: 0), in: textView.textContentManager))
        XCTAssertTrue(coordinator.textView(textView, shouldChangeTextIn: range, replacementString: "("))
        XCTAssertEqual(textView.text, "hello")
    }
}

extension EditorKitAuditRegressionTests {
    // MARK: - Perf Invariants: 2-range Find step & zero-decode Image Signature

    func testFindMatchHighlightStepUpdatesOnlyTwoMatches() {
        let text = String(repeating: "match ", count: 200)
        let storage = NSTextStorage(string: text)
        let matches = (0 ..< 200).map { NSRange(location: $0 * 6, length: 5) }
        let visible = NSRange(location: 0, length: (text as NSString).length)
        let req1 = EditorFindMatchHighlightRequest(generation: 1, matches: matches, currentIndex: 0)
        let req2 = EditorFindMatchHighlightRequest(generation: 1, matches: matches, currentIndex: 1)

        let span = EditorFindMatchHighlight.apply(req1, visibleRange: visible, previouslyDecorated: nil, to: storage)
        let marker2Before = storage.attribute(
            EditorFindMatchHighlightMarker.attribute,
            at: matches[2].location,
            effectiveRange: nil
        ) as? EditorFindMatchHighlightMarker

        _ = EditorFindMatchHighlight.apply(
            req2,
            previous: .init(request: req1, decoratedSpan: span, materialisation: visible),
            visibleRange: visible,
            to: storage
        )
        let marker0After = storage.attribute(
            EditorFindMatchHighlightMarker.attribute,
            at: matches[0].location,
            effectiveRange: nil
        ) as? EditorFindMatchHighlightMarker
        let marker1After = storage.attribute(
            EditorFindMatchHighlightMarker.attribute,
            at: matches[1].location,
            effectiveRange: nil
        ) as? EditorFindMatchHighlightMarker
        let marker2After = storage.attribute(
            EditorFindMatchHighlightMarker.attribute,
            at: matches[2].location,
            effectiveRange: nil
        ) as? EditorFindMatchHighlightMarker

        XCTAssertEqual(marker0After?.role, .other)
        XCTAssertEqual(marker1After?.role, .current)
        XCTAssertTrue(marker2Before === marker2After, "Untouched match 2 must not be cleared or recreated on ⌘G")
    }

    func testFindingTheEditorAsksEachViewOnce() {
        let views = (0 ..< 16).map { _ in CountingView() }
        for (parent, child) in zip(views, views.dropFirst()) {
            parent.addSubview(child)
        }
        views[15].setAccessibilityIdentifier(EditorAccessibility.textViewIdentifier)

        XCTAssertTrue(views[0].firstPlainsongEditorView === views[15])
        XCTAssertEqual(views.map(\.lookups), Array(repeating: 1, count: 16))
    }

    func testExpectedImageSignatureMatchesConstructedMarkerWithoutDecoding() {
        let range = NSRange(location: 0, length: 12)
        let size = NSSize(width: 120, height: 80)
        let expected = WYSIWYGImagePresentationMarker.expectedSignature(
            generation: 7, sourceRange: range, altText: "diagram", canvasSize: size, outcome: nil
        )
        let marker = WYSIWYGImagePresentationMarker(
            generation: 7, sourceRange: range, source: "d.png", altText: "diagram", canvasSize: size, outcome: nil
        )
        XCTAssertEqual(expected, marker.signature)
    }
}

private final class CountingView: NSView {
    var lookups = 0
    override func accessibilityIdentifier() -> String {
        lookups += 1
        return super.accessibilityIdentifier()
    }
}

private final class DummyThumbnailLoader: EditorImageThumbnailLoading {
    func loadThumbnail(
        rootURL _: URL, documentDirectoryRelativePath _: String, source _: String, maxPixelSize _: Int
    ) async -> EditorImageThumbnailOutcome {
        .failed(.missingFile)
    }
}
