import Foundation

@main
enum MarkdownScalingProbe {
    static func main() {
        for argument in CommandLine.arguments.dropFirst(2) {
            guard let size = Int(argument), size > 0 else { fatalError("Expected a positive size") }
            switch CommandLine.arguments[1] {
            case "tab-head", "tab-middle", "tab-last", "enter-cell", "enter-end":
                measureTableKey(CommandLine.arguments[1], rows: size)
            case "fields":
                let keys = (0 ..< size).map { "field\($0)" }
                let source = "---\n" + keys.map { "\($0): sample" }.joined(separator: "\n") + "\n---\nBody"
                measure(size: size) { Frontmatter.parse(source) } verify: { result in
                    result.error == nil && result.block?.fields.map(\.key) == keys &&
                        result.block?.fields
                        .allSatisfy { $0.value == .string("sample") && $0.rawValue == "sample" } == true
                }
            case "columns":
                func row(_ cell: String, separator: String) -> String {
                    Array(repeating: cell, count: size).joined(separator: separator)
                }
                let source = ["A", "---", "中"].map { "|" + row($0, separator: "|") + "|" }.joined(separator: "\n")
                let formatted = ["A  ", "---", "中 "].map {
                    "| " + row($0, separator: " | ") + " |"
                }.joined(separator: "\n")
                measure(size: size) {
                    MarkdownEditing.apply(.formatTable, to: source, selection: NSRange(location: 1, length: 0))
                } verify: { edit in
                    edit?.replacementString == formatted &&
                        edit?.replacementRange == NSRange(location: 0, length: source.utf16.count) &&
                        edit?.newSelection == NSRange(location: 1, length: 0)
                }
            default:
                fatalError("Expected a probe name followed by sizes")
            }
        }
    }

    private static func measureTableKey(_ key: String, rows: Int) {
        let header = "|H|Q|\n|---|---|\n"
        let row = "|茶|x|\n"
        let source = header + String(repeating: row, count: rows)
        let bodyStart = header.utf16.count
        let rowIndex = key == "tab-middle" || key == "enter-cell" ? rows / 2 : rows - 1
        let start = bodyStart + rowIndex * row.utf16.count
        let caret: Int
        let command: MarkdownEditCommand
        let expected: MarkdownEditResult?
        switch key {
        case "enter-cell":
            caret = start + 2
            command = .insertNewline(fileKind: .markdown)
            expected = nil
        case "enter-end":
            caret = start + 5
            command = .insertNewline(fileKind: .markdown)
            expected = MarkdownEditResult(replacementRange: NSRange(location: caret, length: 0),
                                          replacementString: "\n|  |  |",
                                          newSelection: NSRange(location: caret + 3, length: 1))
        default:
            caret = key == "tab-head" ? 3 : start + 1
            command = .insertTab(backwards: false)
            let target = key == "tab-head" ? bodyStart + 1 : start + 3
            expected = MarkdownEditResult(replacementRange: NSRange(location: caret, length: 0),
                                          replacementString: "", newSelection: NSRange(location: target, length: 1))
        }
        measure(size: rows) {
            MarkdownEditing.apply(command, to: source, selection: NSRange(location: caret, length: 0))
        } verify: { $0 == expected }
    }

    private static func measure<Result>(size: Int, operation: () -> Result, verify: (Result) -> Bool) {
        for _ in 0 ..< 3 {
            let start = DispatchTime.now().uptimeNanoseconds
            let result = operation()
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            precondition(verify(result))
            print(size, Double(elapsed) / 1_000_000)
        }
    }
}
