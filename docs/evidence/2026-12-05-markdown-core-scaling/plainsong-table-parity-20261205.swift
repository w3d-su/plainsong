import Foundation

@main
enum TableParity {
    static func main() {
        let headers = ["| α | 🧪 |", "表|書", "|a||", "just a paragraph", "|", #"x\|y"#]
        let delimiters = ["|---|:--|", "---|---", "|---|", "|-|-|", "||", "| -- | x |"]
        let bodies = [
            ["|茶|x|", "|---|---|", "| |後|"],
            [#"|a\|b|c|"#, "|  |", #"\|文"#],
            ["paragraph", "a|b", "--|--", "x|y"],
            ["|  |  |", "wide|body|row", "|a|"],
        ]
        let endings = ["\n", "\r", "\r\n", "\u{2028}", "\u{2029}"]
        let commands: [MarkdownEditCommand] = [.insertTab(backwards: false), .insertTab(backwards: true),
                                               .insertNewline(fileKind: .markdown), .formatTable]
        var document = 0
        for header in headers {
            for delimiter in delimiters {
                for rows in bodies {
                    for index in endings.indices {
                        let lines = ["p|reamble", header, delimiter] + rows
                        var source = lines.enumerated().map { offset, line in
                            offset == 0 ? line : endings[(index + offset) % endings.count] + line
                        }.joined()
                        if document.isMultiple(of: 2) { source += endings[index] }
                        for caret in 0 ... source.utf16.count {
                            for (commandIndex, command) in commands.enumerated() {
                                let edit = MarkdownEditing.apply(command, to: source,
                                                                 selection: NSRange(location: caret, length: 0))
                                var fields = [String(document), String(caret), String(commandIndex)]
                                if let edit {
                                    fields += [String(edit.replacementRange.location), String(edit.replacementRange.length),
                                               Data(edit.replacementString.utf8).base64EncodedString(),
                                               String(edit.newSelection.location), String(edit.newSelection.length)]
                                }
                                print(fields.joined(separator: "\t"))
                            }
                        }
                        document += 1
                    }
                }
            }
        }
    }
}
