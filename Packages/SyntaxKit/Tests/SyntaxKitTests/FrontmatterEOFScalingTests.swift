import Foundation
@testable import SyntaxKit
import XCTest

final class FrontmatterEOFScalingTests: XCTestCase {
    func testCRFrontmatterAtEOFScalesWithLineCount() {
        for bridged in [false, true] {
            let small = preparationTime(lineCount: 16384, bridged: bridged)
            let large = preparationTime(lineCount: 65536, bridged: bridged)
            let storage = bridged ? "bridged" : "native"
            print("CR frontmatter preparation (\(storage)), 16K / 64K lines: \(small) / \(large) seconds")
            XCTAssertLessThan(large, small * 9 + 0.01, storage)
        }
    }

    private func preparationTime(lineCount: Int, bridged: Bool) -> TimeInterval {
        let native = "---\r" + String(repeating: "title: abcdefgh\r", count: lineCount) + "--- \t"
        let source = bridged ? NSMutableString(string: native) as String : native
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
