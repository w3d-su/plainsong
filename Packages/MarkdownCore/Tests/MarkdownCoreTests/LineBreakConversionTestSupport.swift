import Foundation
@testable import MarkdownCore
import XCTest

/// Lines joined with `\n`. Raw string literals (`#"a\"#`) keep backslashes readable.
func doc(_ lines: String...) -> String {
    lines.joined(separator: "\n")
}

struct LineBreakCase {
    let name: String
    let source: String
    let expected: String
    var fileKind: FileKind = .markdown
}

func lineBreakPlan(
    _ operation: LineBreakConversionOperation,
    _ source: String,
    scope: LineBreakConversionScope = .document,
    fileKind: FileKind = .markdown
) -> LineBreakConversion {
    LineBreakConverter.convert(operation, in: source, scope: scope, fileKind: fileKind)
}

func lineBreakResult(
    _ operation: LineBreakConversionOperation,
    _ source: String,
    scope: LineBreakConversionScope = .document,
    fileKind: FileKind = .markdown
) -> String {
    lineBreakPlan(operation, source, scope: scope, fileKind: fileKind).applied(to: source)
}

func assertConversions(
    _ operation: LineBreakConversionOperation,
    _ cases: [LineBreakCase],
    file: StaticString = #filePath,
    line: UInt = #line
) {
    for testCase in cases {
        XCTAssertEqual(
            lineBreakResult(operation, testCase.source, fileKind: testCase.fileKind),
            testCase.expected,
            "\(operation) — \(testCase.name)",
            file: file,
            line: line
        )
    }
}

/// Every operation leaves `source` as it is.
func assertUntouched(
    _ name: String,
    _ source: String,
    fileKind: FileKind = .markdown,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    for operation in LineBreakConversionOperation.allCases {
        XCTAssertEqual(
            lineBreakPlan(operation, source, fileKind: fileKind).edits,
            [],
            "\(operation) — \(name)",
            file: file,
            line: line
        )
    }
}
