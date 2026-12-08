import AppKit

@main
enum TableNavigationProbe {
    static func main() {
        for rows in [4, 8192] {
            let header = "a|b\r\n---|---\r\n"
            let workloads = [
                ("ascii", header, "| a | b |\r\n", rows),
                ("delimiter", header, "|---|---|\r\n", rows),
                ("escaped", header, #"a\\|b"# + "\r\n", rows),
                ("wide", header, "|" + String(repeating: "x", count: 4100) + "|y|\r\n", min(rows, 200)),
                ("mismatched", "", "a|b\r\n---|---|---\r\n", rows),
            ]
            for (shape, prefix, row, count) in workloads {
                let body = prefix + String(repeating: row, count: count)
                let source = body + "left|right"
                let caret = NSRange(location: body.utf16.count + 7, length: 0)
                let expected = shape == "mismatched" ? nil : MarkdownEditResult(
                    replacementRange: NSRange(location: caret.location, length: 0), replacementString: "",
                    newSelection: NSRange(location: body.utf16.count, length: 4)
                )
                let storage = NSTextStorage(string: source)
                for sample in 0..<5 {
                    let start = DispatchTime.now().uptimeNanoseconds
                    let edit = MarkdownEditing.apply(.insertTab(backwards: true), in: storage, selection: caret)
                    let elapsed = DispatchTime.now().uptimeNanoseconds - start
                    precondition(edit == expected)
                    print(count, shape, sample, elapsed, separator: "\t")
                }
            }
        }
    }
}
