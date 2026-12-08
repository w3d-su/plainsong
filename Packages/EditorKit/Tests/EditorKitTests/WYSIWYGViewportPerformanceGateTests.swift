import AppKit
@testable import EditorKit
import MarkdownCore
import XCTest

/// B10, L8 and I8 time the fold recompute over one paragraph. Production requests the
/// native viewport, which STTextView 2.4 (#180) extends up to half a screen above the
/// visible area, padded by `EditorHighlightViewport.padded`. This gate takes that request
/// range from a laid-out 1200 x 800 editor on the 1 MB fixture, then times the shipped
/// link-folding highlight and attribute apply over it, against the same
/// `project-reference.md` §12 50 ms highlight budget.
///
/// The range comes from the presented layout, not the raw one. The windowed editor has the
/// app's chrome (`MarkdownTextView.makeNSView`: line-number gutter, 1.25 line height), and
/// the WYSIWYG presentation is applied over each requested range until the viewport lies
/// inside a presented range. Folded links and emphasis rewrap lines, and an image
/// placeholder makes its line as tall as its canvas, so both move the viewport. Each
/// workspace kind gets its own range: a single file has no image loader, so its images stay
/// raw; in a folder workspace the fixture's images, which do not exist, show missing-file
/// placeholders. The timed editor is a separate scroll view outside the window with its
/// viewport at the top, so in-window layout of the folded viewport and image markers are
/// not timed.
@MainActor
final class WYSIWYGViewportPerformanceGateTests: XCTestCase {
    fileprivate enum Workspace: String, CaseIterable {
        case singleFile = "single file"
        case folder
    }

    fileprivate struct ProductionRequest {
        let visibleRange: NSRange
        let requestRange: NSRange
        let presentationPasses: Int
    }

    /// A shown WYSIWYG editor holding the fixture, set up as the app sets one up.
    fileprivate struct AppEditor {
        let window: NSWindow
        let textView: MarkdownSTTextView
        let coordinator: MarkdownTextViewCoordinator
        let text: String
        let selection: NSRange
    }

    fileprivate struct UnsettledViewport: Error {}

    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        windows.forEach { $0.close() }
        windows.removeAll()
    }

    func testFoldRecomputeOverTheProductionViewportRequestStaysUnderFiftyMilliseconds() async throws {
        let fixture = try String(contentsOf: Self.repoRoot.appending(path: "Fixtures/large-1mb.md"))
        let storage = fixture as NSString
        let secondHalf = NSRange(location: storage.length / 2, length: storage.length - storage.length / 2)
        let editLocation = storage.range(of: "ordinary prose", options: [], range: secondHalf).location
        XCTAssertNotEqual(editLocation, NSNotFound)
        let caretParagraph = storage.paragraphRange(for: NSRange(location: editLocation, length: 0))

        let highlightService = MarkdownHighlightService()
        for workspace in Workspace.allCases {
            let request = try await productionRequest(
                in: fixture,
                caret: editLocation,
                workspace: workspace,
                highlightService: highlightService
            )
            // The viewport holds several paragraphs; a paragraph-sized range would repeat the
            // B10/L8 measurement.
            XCTAssertGreaterThan(request.visibleRange.length, 2 * caretParagraph.length, workspace.rawValue)

            _ = try await measure(fixture, request.requestRange, editLocation, highlightService)
            var samples: [Double] = []
            var highlightedLength = 0
            for _ in 0 ..< 3 {
                let result = try await measure(fixture, request.requestRange, editLocation, highlightService)
                XCTAssertTrue(result.didApplyHighlight)
                XCTAssertEqual(result.selectionAfterApply.location, editLocation + "measured ".utf16.count)
                highlightedLength = result.highlightedRange.length
                samples.append(result.elapsedMilliseconds)
            }

            let maximum = try XCTUnwrap(samples.max())
            print(String(
                format: "WYSIWYG production-viewport fold highlight/apply (%@) max: %.3f ms samples %@ " +
                    "visible %ld request %ld highlighted %ld UTF-16 after %ld presentation passes",
                workspace.rawValue,
                maximum,
                samples.map { String(format: "%.3f", $0) }.description,
                request.visibleRange.length,
                request.requestRange.length,
                highlightedLength,
                request.presentationPasses
            ))
            assertPerformanceBudget(
                maximum,
                lessThanOrEqualTo: 50,
                metric: "WYSIWYG production-viewport fold highlight/apply (\(workspace.rawValue))"
            )
        }
    }
}

private extension WYSIWYGViewportPerformanceGateTests {
    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// The range `MarkdownEditorView` requests after a WYSIWYG editor scrolls to `caret` and
    /// the presentation over that viewport has settled.
    func productionRequest(
        in text: String,
        caret: Int,
        workspace: Workspace,
        highlightService: MarkdownHighlightService
    ) async throws -> ProductionRequest {
        let selection = NSRange(location: caret, length: 0)
        let editor = try makeAppEditor(text: text, selection: selection, workspace: workspace)
        // A shown window costs every later Core Animation commit, so it must not stay on
        // screen while the samples run (docs/perf/2026-11-13-wysiwyg-viewport-gate-leftover-windows.md).
        defer {
            editor.coordinator.detachImageThumbnailPresentation(from: editor.textView)
            editor.window.orderOut(nil)
        }

        var presentedRange: NSRange?
        for pass in 1 ... 6 {
            let visibleRange = try scrollCaretIntoView(selection, in: editor.textView)
            let requestRange = MarkdownEditorView.highlightRequestRange(
                visibleRange: visibleRange,
                selection: selection
            )
            if let presentedRange, NSIntersectionRange(presentedRange, visibleRange) == visibleRange {
                try await assertPresented(visibleRange, caret: caret, workspace: workspace, in: editor.textView)
                return ProductionRequest(
                    visibleRange: visibleRange,
                    requestRange: requestRange,
                    presentationPasses: pass - 1
                )
            }
            presentedRange = await present(requestRange, revision: pass, highlightService: highlightService, in: editor)
        }
        XCTFail("The \(workspace.rawValue) viewport never settled inside a presented range")
        throw UnsettledViewport()
    }

    /// A shown 1200 x 800 WYSIWYG editor holding `text`, with an image loader for a folder
    /// workspace. The fixture's images do not exist, so the loader reports them missing.
    func makeAppEditor(
        text: String,
        selection: NSRange,
        workspace: Workspace
    ) throws -> AppEditor {
        let frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        let scrollView = MarkdownSTTextView.scrollableTextView(frame: frame)
        let textView = try XCTUnwrap(scrollView.documentView as? MarkdownSTTextView)
        configureLikeTheApp(textView)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scrollView
        window.orderFront(nil)
        windows.append(window)

        textView.text = text
        textView.textSelection = selection
        let coordinator = MarkdownTextViewCoordinator(text: .constant(text), selection: .constant(selection))
        textView.textDelegate = coordinator
        XCTAssertTrue(textView.setWYSIWYGZeroWidthFoldingEnabled(true))
        if workspace == .folder {
            coordinator.updateImageThumbnailPresentationConfiguration(
                EditorImageThumbnailConfiguration(
                    loader: TestEditorImageThumbnailLoader(outcomes: [:]),
                    rootURL: URL(fileURLWithPath: "/tmp/PlainsongViewportGate", isDirectory: true),
                    documentDirectoryRelativePath: ""
                ),
                documentIdentity: EditorDocumentIdentity(rawValue: "viewport-gate"),
                isPresentationEnabled: true,
                in: textView
            )
        }
        return AppEditor(
            window: window,
            textView: textView,
            coordinator: coordinator,
            text: text,
            selection: selection
        )
    }

    /// Applies the shipped link-folding presentation over `requestRange` the way the editor
    /// applies a highlight result, then the image presentation from its fold plan. Returns
    /// the range the highlight covered.
    func present(
        _ requestRange: NSRange,
        revision: Int,
        highlightService: MarkdownHighlightService,
        in editor: AppEditor
    ) async -> NSRange {
        let highlighted = await highlightService.highlight(
            editor.text,
            fileKind: .markdown,
            visibleRange: requestRange,
            theme: .standard,
            fontName: MarkdownSyntaxHighlighter.systemMonospacedFontName,
            fontSize: MarkdownSyntaxHighlighter.defaultFont.pointSize,
            developmentPresentation: .inlineFoldRevealWithLinkFolding,
            selection: editor.selection
        )
        XCTAssertTrue(MarkdownTextView.applyHighlightedText(
            HighlightedText(
                revision: revision,
                range: highlighted.range,
                text: highlighted.text,
                foldPlan: highlighted.foldPlan
            ),
            to: editor.textView
        ))
        editor.coordinator.applyImageThumbnailPresentation(
            foldPlan: highlighted.foldPlan,
            in: editor.textView,
            forceReapply: false
        )
        return highlighted.range
    }

    /// `MarkdownTextView.makeNSView` with the app's defaults (line numbers on, 1.25 line height).
    func configureLikeTheApp(_ textView: MarkdownSTTextView) {
        let font = MarkdownSyntaxHighlighter.defaultFont
        textView.highlightSelectedLine = true
        textView.isHorizontallyResizable = false
        textView.font = font
        EditorSyntaxThemeChrome.apply(
            MarkdownSyntaxTheme.builtIn(.standard),
            showsLineNumbers: true,
            font: font,
            to: textView
        )
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.setParagraphStyle(.default)
        paragraphStyle.lineHeightMultiple = 1.25
        textView.defaultParagraphStyle = paragraphStyle
    }

    func scrollCaretIntoView(_ selection: NSRange, in textView: MarkdownSTTextView) throws -> NSRange {
        // Each scroll corrects TextKit's estimate of the unlaid text above the caret.
        var visibleRange = NSRange(location: NSNotFound, length: 0)
        for _ in 0 ..< 8 where !NSLocationInRange(selection.location, visibleRange) {
            textView.scrollRangeToVisible(selection)
            textView.layoutSubtreeIfNeeded()
            visibleRange = try XCTUnwrap(MarkdownTextView.visibleTextRange(of: textView))
        }
        XCTAssertTrue(
            NSLocationInRange(selection.location, visibleRange),
            "viewport \(visibleRange) caret \(selection.location)"
        )
        return visibleRange
    }

    /// The measured viewport shows folded delimiters, and in a folder workspace the caret
    /// paragraph's image as a missing-file placeholder.
    func assertPresented(
        _ visibleRange: NSRange,
        caret: Int,
        workspace: Workspace,
        in textView: MarkdownSTTextView
    ) async throws {
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: textView))
        var foldedRuns = 0
        var imageMarkers = 0
        storage.enumerateAttributes(in: visibleRange) { attributes, _, _ in
            if WYSIWYGInlineFoldPresentation.containsFoldedDelimiterAttributes(attributes) {
                foldedRuns += 1
            }
            if attributes[WYSIWYGImagePresentationMarker.attribute] != nil {
                imageMarkers += 1
            }
        }
        XCTAssertGreaterThan(foldedRuns, 0, "\(workspace.rawValue): the viewport must be measured folded")

        let source = storage.string as NSString
        let paragraph = source.paragraphRange(for: NSRange(location: caret, length: 0))
        let imageStart = source.range(of: "![", options: [], range: paragraph).location
        XCTAssertNotEqual(imageStart, NSNotFound)
        let imageEnd = NSMaxRange(source.range(
            of: ")",
            options: [],
            range: NSRange(location: imageStart, length: NSMaxRange(paragraph) - imageStart)
        ))
        let imageRange = NSRange(location: imageStart, length: imageEnd - imageStart)
        switch workspace {
        case .singleFile:
            XCTAssertEqual(imageMarkers, 0, "a single file has no image loader, so images stay raw")
        case .folder:
            let marker = try await WYSIWYGImageThumbnailGateSupport.waitForMarker(
                in: textView,
                range: imageRange,
                matching: { $0.visualState == .failed }
            )
            XCTAssertEqual(marker.sourceRange, imageRange)
        }
    }

    func measure(
        _ fixture: String,
        _ requestRange: NSRange,
        _ editLocation: Int,
        _ highlightService: MarkdownHighlightService
    ) async throws -> EditorPerformanceProbe.VisibleRangeHighlightUpdateResult {
        try await EditorPerformanceProbe.measureVisibleRangeHighlightUpdate(
            fixtureText: fixture,
            fileKind: .markdown,
            visibleRange: requestRange,
            editLocation: editLocation,
            insertion: "measured ",
            developmentPresentation: .inlineFoldRevealWithLinkFolding,
            highlightService: highlightService
        )
    }
}
