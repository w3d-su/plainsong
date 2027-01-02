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
}
