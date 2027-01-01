import AppKit
@testable import EditorKit
import SwiftUI
import XCTest

@MainActor
final class EditorNativeSourceCacheTests: XCTestCase {
    private let body = String(repeating: "段落 👩🏽‍💻 with ordinary text\r\n", count: 320)

    func testTypingPublishesTheActualStorageEditWithoutRecopyingEveryParagraph() {
        let model = Model()
        model.text = "#Title\n" + body
        let coordinator = MarkdownTextViewCoordinator(
            text: Binding(get: { model.text }, set: { model.text = $0 }),
            selection: .constant(nil)
        )
        let view = MarkdownSTTextView(frame: .zero)
        view.text = model.text
        view.textDelegate = coordinator
        view.textSelection = NSRange(location: 1, length: 0)
        view.insertText(" ", replacementRange: .notFound)
        let copies = coordinator.nativeSourceCache.incrementalCopies
        for _ in 0 ..< 3 {
            view.deleteBackward(nil)
            XCTAssertTrue(model.text.utf8.elementsEqual(("#Title\n" + body).utf8))
            view.insertText(" ", replacementRange: .notFound)
            XCTAssertTrue(model.text.utf8.elementsEqual(("# Title\n" + body).utf8))
            XCTAssertEqual(view.selectedRange(), NSRange(location: 2, length: 0))
        }
        XCTAssertGreaterThanOrEqual(coordinator.nativeSourceCache.incrementalCopies - copies, 6)
    }

    func testHighlightingAndCanonicalEquivalencePreserveExactBytes() throws {
        let cache = EditorNativeSourceCache()
        let storage = NSTextStorage(string: body + "é\n🇹🇼")
        let first = try XCTUnwrap(cache.copy(from: storage))
        storage.replaceCharacters(in: NSRange(location: body.utf16.count, length: 1), with: "e\u{301}")
        storage.addAttribute(.foregroundColor, value: NSColor.red, range: NSRange(location: 0, length: storage.length))
        let second = try XCTUnwrap(cache.copy(from: storage))
        XCTAssertFalse(second.utf8.elementsEqual(first.utf8))
        XCTAssertTrue(second.utf8.elementsEqual((body + "e\u{301}\n🇹🇼").utf8))
        XCTAssertEqual(cache.incrementalCopies, 1)
        storage.replaceCharacters(in: NSRange(location: storage.length - 4, length: 4), with: "")
        try check(cache, storage)
    }

    func testUnchangedReadsShareStorageButSameLengthTailEditPublishesNewBytes() throws {
        let cache = EditorNativeSourceCache()
        let storage = NSTextStorage(string: body + "臺")
        let initial = try XCTUnwrap(cache.copy(from: storage))
        storage.replaceCharacters(in: NSRange(location: storage.length - 1, length: 1), with: "台")
        let changed = try XCTUnwrap(cache.copy(from: storage))
        XCTAssertTrue(changed.utf8.elementsEqual((body + "台").utf8))
        XCTAssertFalse(initial.utf8.elementsEqual(changed.utf8))
        storage.addAttribute(.foregroundColor, value: NSColor.red, range: NSRange(location: 0, length: 1))
        let repeated = try XCTUnwrap(cache.copy(from: storage))
        let sharesBuffer = changed.utf8.withContiguousStorageIfAvailable { first in
            repeated.utf8.withContiguousStorageIfAvailable { second in
                first.baseAddress == second.baseAddress
            } ?? false
        }
        XCTAssertEqual(sharesBuffer, true)
        storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "👩🏽‍💻")
        try check(cache, storage)
        XCTAssertEqual(cache.incrementalCopies, 2)
    }

    func testTailEditInsideGraphemeFallsBackToExactStorage() throws {
        for cluster in ["e\u{301}", "\r\n", "👩‍💻"] {
            let cache = EditorNativeSourceCache()
            let storage = NSTextStorage(string: body + cluster)
            try check(cache, storage)
            let firstScalar = try XCTUnwrap(cluster.unicodeScalars.first)
            let inside = storage.length - cluster.utf16.count + firstScalar.utf16.count
            storage.replaceCharacters(in: NSRange(location: inside, length: 0), with: "中")
            try check(cache, storage)
            XCTAssertEqual(cache.incrementalCopies, 0, cluster.debugDescription)
        }
    }

    func testSeparateEditsAndChangingStorageCannotReuseAStaleSnapshot() throws {
        let cache = EditorNativeSourceCache()
        let first = NSTextStorage(string: "123\n" + body)
        let second = NSTextStorage(string: "456\n" + body)
        try check(cache, first)
        first.replaceCharacters(in: NSRange(location: 0, length: 1), with: "a")
        first.replaceCharacters(in: NSRange(location: first.length, length: 0), with: "b")
        try check(cache, first)
        first.replaceCharacters(in: NSRange(location: 1, length: 1), with: "c")
        try check(cache, second)
        try check(cache, first)
        XCTAssertEqual(cache.incrementalCopies, 0)
    }

    func testBatchOpenTransactionAndOversizedParagraphMatchFullRead() throws {
        let cache = EditorNativeSourceCache()
        let storage = NSTextStorage(string: body)
        try check(cache, storage)
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 0, length: 1), with: "a")
        try check(cache, storage)
        storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "x")
        storage.endEditing()
        try check(cache, storage)
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: String(repeating: "a", count: 5000))
        try check(cache, storage)
        XCTAssertEqual(cache.incrementalCopies, 0)
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "e")
        storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "\u{301}")
        storage.endEditing()
        try check(cache, storage)
    }

    func testDeletingHalfOfASurrogatePairDoesNotPublishTheUnchangedEmoji() throws {
        let cache = EditorNativeSourceCache()
        let storage = NSTextStorage(string: body + "🐥\n")
        try check(cache, storage)
        storage.mutableString.deleteCharacters(in: NSRange(location: body.utf16.count, length: 1))
        XCTAssertEqual(storage.mutableString.character(at: body.utf16.count), 0xDC25)
        XCTAssertNil(cache.copy(from: storage))
        XCTAssertEqual(cache.incrementalCopies, 0)
        storage.mutableString.replaceCharacters(in: NSRange(location: body.utf16.count, length: 1), with: "🐥")
        try check(cache, storage)
    }

    private func check(_ cache: EditorNativeSourceCache, _ storage: NSTextStorage) throws {
        let result = try XCTUnwrap(cache.copy(from: storage))
        XCTAssertTrue(result.utf8.elementsEqual(storage.string.utf8))
    }

    private final class Model {
        var text = ""
    }

    /// Files joined with `cat` keep the byte order mark of the second one. Without it the copy is one
    /// unit short, and every edit after it lands one character too late.
    func testTypingAfterAByteOrderMarkStaysInPlace() throws {
        let cache = EditorNativeSourceCache()
        let head = "first file\n\u{FEFF}"
        let storage = NSTextStorage(string: head + "body line\n" + String(repeating: "plain ascii\n", count: 700))
        try check(cache, storage)
        for (offset, character) in "hello ".enumerated() {
            let location = head.utf16.count + offset
            storage.replaceCharacters(in: NSRange(location: location, length: 0), with: String(character))
            try check(cache, storage)
        }
        XCTAssertTrue(storage.string.hasPrefix(head + "hello body line"))
        XCTAssertEqual(cache.incrementalCopies, 6)
    }
}
