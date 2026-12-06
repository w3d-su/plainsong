import Foundation

if CommandLine.arguments.contains("edge") {
    for text in ["a\r\nb", "a$\u{301}b", "a\nb", "a\rb", "a＄b"] {
        let selection = NSRange(location: 0, length: text.utf16.count)
        let result = MathEditing.insertInlineMath(in: text, selection: selection, fileKind: .markdown)
        print("\(String(reflecting: text))\t\(result == nil ? "refused" : "wrapped")")
    }
    exit(0)
}
if CommandLine.arguments.contains("padding") {
    let parts = ["", "a", "\r", "\n", "\r\n", "x", "😀", "\u{0085}", "\u{2028}"]
    let neighbors = Set(parts.flatMap { first in parts.flatMap { second in parts.map { first + second + $0 } } }).sorted()
    for textBefore in neighbors {
        for textAfter in neighbors {
            let text = textBefore + "z" + textAfter
            let selection = NSRange(location: textBefore.utf16.count, length: 1)
            let edit = MathEditing.insertDisplayMath(in: text, selection: selection, fileKind: .markdown)!
            print("\(edit.replacementRange.location),\(edit.newSelection.location),\(Data(edit.replacementString.utf8).base64EncodedString())")
        }
    }
    exit(0)
}
if CommandLine.arguments.contains("verify") {
    var state: UInt64 = 251
    func pick(_ bound: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 32) % UInt64(bound))
    }
    let pieces = ["", "abc", "中😀", "e\u{301}", "\u{FEFF}---", "---", "+++  ", "~~~MaTh", "`````",
                  "``` a`b", "    ```", "\t$$", "    $$", "\u{00A0}$$\u{2009}", "$$", "```, ```",
                  "```math", "$5 $$ `", "~~~x", "~~~", "a$b$c", "```math ~", "$a\\$b$", "`$x$`",
                  "> h", "| x", "import x", "\u{4E0A}", "x\u{2028}$$\u{2029}", ";\u{0000}"]
    var records = 0
    for fixture in 0..<350 {
        var text = ""
        for index in 0..<(1 + pick(12)) {
            if index > 0 { text += ["\n", "\r\n", "\r"][pick(3)] }
            text += pieces[pick(pieces.count)]
        }
        let count = text.utf16.count
        for offset in 0...count {
            for length in [0, min(1, count - offset), pick(count - offset + 1)] {
                let selection = NSRange(location: offset, length: length)
                for display in [false, true] {
                    let verdict = MathInsertionContext.evaluate(in: text, selection: selection,
                                                              fileKind: fixture.isMultiple(of: 2) ? .markdown : .mdx,
                                                              display: display)
                    switch verdict {
                    case .allowed: print("a")
                    case .refused: print("r")
                    case let .existingFormula(inner): print("f\(inner.location),\(inner.length)")
                    }
                    records += 1
                }
            }
        }
    }
    FileHandle.standardError.write(Data("\(records) verdicts\n".utf8))
    exit(0)
}
let lengths = CommandLine.arguments.dropFirst().compactMap(Int.init)
for count in lengths {
    for (name, line) in [("ascii-lf", "paragraph 123\n"), ("unicode-crlf", "段落😀 abc\r\n"),
                         ("mixed", "abc\r文章\u{301}😀\npara\r\n"),
                         ("inline", "Use `$value` or $3 for 中😀.\n"),
                         ("blocks", "~~~math\r\nx + 1\r\n~~~\r\n"),
                         ("longline", String(repeating: "字", count: 256) + "\n"),
                         ("unicode-blocks", "~~~math\r\n方程😀\r\n~~~\r\n"),
                         ("bridged", "段落😀 abc\r\n"),
                         ("near-start", "段落😀 abc\r\n")] {
        let source = String(repeating: line, count: count)
        let text = name == "bridged" ? (NSMutableString(string: source).copy() as! NSString) as String : source
        let end = name == "near-start" ? 0 : text.utf16.count
        for sample in 0..<3 {
            let start = DispatchTime.now().uptimeNanoseconds
            let edit = MathEditing.insertInlineMath(in: text, selection: NSRange(location: end, length: 0), fileKind: .markdown)
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            precondition(edit?.replacementString == "$x$" && edit?.newSelection == NSRange(location: end + 1, length: 1))
            print("\(name)\t\(count)\t\(sample)\t\(elapsed)")
        }
    }
}
