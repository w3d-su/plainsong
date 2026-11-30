import Foundation
@testable import SyntaxKit
import XCTest

final class FrontmatterEOFScalingTests: XCTestCase {
    func testCRFrontmatterAtEOFScalesWithLineCount() {
        let small = preparationTime(lineCount: 16384)
        let large = preparationTime(lineCount: 65536)
        print("CR frontmatter preparation, 16K / 64K lines: \(small) / \(large) seconds")
        XCTAssertLessThan(large, small * 9 + 0.01)
    }

    private func preparationTime(lineCount: Int) -> TimeInterval {
        let source = "---\r" + String(repeating: "title: abcdefgh\r", count: lineCount) + "--- \t"
        let expected = NSRange(location: 0, length: source.utf16.count)
        var best = TimeInterval.infinity
        for _ in 0 ..< 3 {
            let start = ProcessInfo.processInfo.systemUptime
            let fragment = MarkdownParseFragment(source)
            best = min(best, ProcessInfo.processInfo.systemUptime - start)
            XCTAssertEqual(fragment.frontmatterRangeAtEOF, expected)
        }
        return best
    }
}
