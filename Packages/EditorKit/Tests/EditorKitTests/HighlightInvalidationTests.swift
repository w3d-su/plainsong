import AppKit
@testable import EditorKit
import STTextView
import XCTest

@MainActor
final class HighlightInvalidationTests: XCTestCase {
    func testReapplyingPlainStyleReplacesOneChangedRunAndSkipsEqualRuns() throws {
        let body = String(repeating: "ordinary text\n", count: 32) + "🐦" + String(repeating: "more text\n", count: 32)
        let textView = STTextView(frame: .zero)
        let prefix = "前言\n"
        textView.text = prefix + body + "後記\n"
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: textView))
        let range = NSRange(location: prefix.utf16.count, length: body.utf16.count)
        let plain = NSAttributedString(string: body, attributes: [.font: MarkdownSyntaxHighlighter.defaultFont])
        let presentation = HighlightedText(revision: 1, range: range, text: AttributedString(plain))
        XCTAssertTrue(MarkdownTextView.applyHighlightedText(presentation, to: textView))
        let expected = NSAttributedString(attributedString: storage)
        let bird = (storage.string as NSString).range(of: "🐦")
        for change in [
            NSRange(location: range.location, length: 1),
            bird,
            NSRange(location: NSMaxRange(range) - 2, length: 2),
        ] {
            storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: change)
            let edits = observeEdits(in: storage) {
                XCTAssertTrue(MarkdownTextView.applyHighlightedText(presentation, to: textView))
            }
            XCTAssertEqual(edits, [range])
            XCTAssertTrue(storage.isEqual(to: expected))
        }
        XCTAssertTrue(observeEdits(in: storage) {
            XCTAssertTrue(MarkdownTextView.applyHighlightedText(presentation, to: textView))
        }.isEmpty)
    }

    func testRemovingAHeadingRestoresPlainTextWithTheConfiguredLineSpacing() throws {
        let textView = STTextView(frame: .zero)
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = 1.25
        textView.defaultParagraphStyle = style
        let body = "Title\n" + String(repeating: "ordinary paragraph\n", count: 60)
        textView.text = "# " + body
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: textView))
        func applySyntax() {
            let highlight = MarkdownSyntaxHighlighter().highlight(
                storage.string, fileKind: .markdown, visibleRange: NSRange(location: 0, length: storage.length)
            )
            XCTAssertTrue(MarkdownTextView.applyHighlightedText(
                HighlightedText(revision: 1, range: highlight.range, text: highlight.text), to: textView
            ))
        }
        applySyntax()
        textView.insertText("", replacementRange: NSRange(location: 0, length: 2))
        XCTAssertEqual(storage.string, body)
        let edits = observeEdits(in: storage, applySyntax)
        XCTAssertFalse(edits.isEmpty)
        let following = "Title\n".utf16.count
        XCTAssertEqual(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont,
                       storage.attribute(.font, at: following, effectiveRange: nil) as? NSFont)
        for offset in [0, following, storage.length - 1] {
            XCTAssertEqual(storage.attribute(.paragraphStyle, at: offset, effectiveRange: nil) as? NSParagraphStyle,
                           style)
        }
        XCTAssertTrue(observeEdits(in: storage, applySyntax).isEmpty)
    }

    func testMissingFontKeepsTheFullRunForFontSubstitution() throws {
        let source = "before\nmiddle\nafter"
        let view = MarkdownSTTextView(frame: .zero)
        view.text = source
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: view))
        let range = NSRange(location: 0, length: storage.length)
        storage.setAttributes([:], range: range)
        storage.addAttribute(.underlineStyle, value: 1, range: (source as NSString).range(of: "middle"))
        let incoming = HighlightedText(revision: 1, range: range, text: AttributedString(source))
        let edits = observeEdits(in: storage) {
            XCTAssertTrue(MarkdownTextView.applyHighlightedText(incoming, to: view))
        }
        XCTAssertEqual(edits, [range])
        XCTAssertNil(storage.attribute(.underlineStyle, at: 8, effectiveRange: nil))
    }

    func testReplacingAMultilineRunPreservesFindAndImageMarkers() throws {
        let source = "unchanged\nneedle\nmiddle\n![alt](fixture.png)\nunchanged"
        let view = MarkdownSTTextView(frame: .zero)
        view.text = source
        XCTAssertTrue(view.setWYSIWYGZeroWidthFoldingEnabled(true))
        let storage = try XCTUnwrap(MarkdownTextView.textStorage(of: view))
        let range = NSRange(location: 0, length: storage.length)
        let plain = NSAttributedString(string: source, attributes: [.font: MarkdownSyntaxHighlighter.defaultFont])
        let incoming = HighlightedText(revision: 1, range: range, text: AttributedString(plain))
        XCTAssertTrue(MarkdownTextView.applyHighlightedText(incoming, to: view))
        let match = (source as NSString).range(of: "needle")
        let image = (source as NSString).range(of: "![alt](fixture.png)")
        let middle = (source as NSString).range(of: "middle")
        let marker = WYSIWYGImagePresentationMarker(
            generation: 12, sourceRange: image, source: "fixture.png", altText: "alt",
            canvasSize: NSSize(width: 100, height: 60), outcome: nil
        )
        view.applyWYSIWYGImagePresentationMarkers([marker], replacing: [], generation: 12, forceReapply: true)
        _ = EditorFindMatchHighlight.apply(
            EditorFindMatchHighlightRequest(generation: 7, matches: [match], currentIndex: 0),
            visibleRange: nil, previouslyDecorated: nil, to: storage
        )
        storage.addAttribute(.underlineStyle, value: 1, range: middle)
        let edits = observeEdits(in: storage) {
            XCTAssertTrue(MarkdownTextView.applyHighlightedText(incoming, to: view))
        }
        XCTAssertEqual(edits, [range])
        XCTAssertNil(storage.attribute(.underlineStyle, at: middle.location, effectiveRange: nil))
        let findMarker = storage.attribute(EditorFindMatchHighlightMarker.attribute,
                                           at: match.location, effectiveRange: nil) as? EditorFindMatchHighlightMarker
        XCTAssertEqual(findMarker?.generation, 7)
        XCTAssertEqual(storage.attribute(.backgroundColor, at: match.location, effectiveRange: nil) as? NSColor,
                       EditorFindMatchHighlight.backgroundColor(for: .current))
        XCTAssertTrue(storage.attribute(WYSIWYGImagePresentationMarker.attribute, at: image.location,
                                        effectiveRange: nil) as? WYSIWYGImagePresentationMarker === marker)
    }

    private func observeEdits(in storage: NSTextStorage, _ apply: () -> Void) -> [NSRange] {
        var edits: [NSRange] = []
        let record: @MainActor () -> Void = { edits.append(storage.editedRange) }
        let observer = NotificationCenter.default.addObserver(
            forName: NSTextStorage.willProcessEditingNotification, object: storage, queue: nil
        ) { _ in
            MainActor.assumeIsolated { record() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        apply()
        return edits
    }
}
