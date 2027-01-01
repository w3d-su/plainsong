import Foundation
@testable import MarkdownCore
import XCTest

final class SourceLineIndexTests: XCTestCase {
    func testIncrementalSpliceEqualsFreshIndexAcrossDifferentBlockBoundaries() {
        let source = String(repeating: "x\n", count: 511) + "x"
        var incremental = SourceLineIndex(text: source)
        let range = NSRange(location: 1, length: 0)

        XCTAssertTrue(incremental.replaceCharacters(in: range, with: "\n"))
        let rebuiltText = (source as NSString).replacingCharacters(in: range, with: "\n")
        let rebuilt = SourceLineIndex(text: rebuiltText)

        XCTAssertEqual(incremental.lineStarts, rebuilt.lineStarts)
        XCTAssertEqual(incremental, rebuilt)
    }

    func testMultiBlockUInt32LineIndexLookupAndCrossBoundaryEdits() {
        let lines = (0 ..< 2500).map { "line-\($0) 繁體" }
        let source = lines.joined(separator: "\n") + "\n"
        var index = SourceLineIndex(text: source)
        let utf16Index = SourceLineIndex(utf16: source as NSString)
        XCTAssertEqual(index, utf16Index)
        XCTAssertEqual(index.lineCount, 2501)
        for line in [1, 1024, 1025, 2048, 2049, 2500, 2501] {
            let offset = index.utf16Offset(forOneBasedLine: line)
            XCTAssertEqual(index.oneBasedLine(containingUTF16Offset: offset), line)
        }

        let crossRange = NSRange(location: index.utf16Offset(forOneBasedLine: 1023), length: 40)
        XCTAssertTrue(index.replaceCharacters(in: crossRange, with: "alpha\nbeta\ngamma"))
        let edited = (source as NSString).replacingCharacters(in: crossRange, with: "alpha\nbeta\ngamma")
        XCTAssertEqual(index, SourceLineIndex(text: edited))
    }
}
