import Foundation

@main
enum ResultAudit {
    static func boundaries(_ text: String) -> Set<Int> {
        var result: Set<Int> = [0]
        var offset = 0
        for scalar in text.unicodeScalars {
            offset += scalar.utf16.count
            result.insert(offset)
        }
        return result
    }

    static func main() {
        let fixtures = [
            "| 😀 | z |\n|---|---|\n|x|😀|\n",
            "a|😀\r\n-|-\r\n😀😀|b", "😀|x\r-|-",
            "3. 😀\n4. 🍵", "> 😀\r\n> 𐀀", "- [ ] 😀\n- [x] e\u{301}",
            "**😀** e\u{301}", "$😀$ \"𐀀\"", "[😀](文)", "\t😀\r### 茶",
            "> 😀\n> 𐀀", "> 😀\r> 𐀀",
        ]
        let commands: [(String, MarkdownEditCommand)] = [
            ("table", .formatTable), ("tab", .insertTab(backwards: false)), ("backTab", .insertTab(backwards: true)),
            ("enter", .insertNewline(fileKind: .markdown)), ("checkbox", .toggleCheckbox),
            ("heading", .format(.heading(level: 2))), ("paragraph", .format(.paragraph)), ("quote", .format(.quote)),
            ("inline", .format(.insertInlineMath)), ("display", .format(.insertDisplayMath)),
            ("link", .format(.link)), ("code", .format(.codeFence)), ("bold", .format(.bold)),
            ("pair", .type("(", fileKind: .markdown)),
        ]
        for (index, source) in fixtures.enumerated() {
            let original = Array(source.utf16)
            let valid = boundaries(source)
            for (name, command) in commands {
                var proposed = 0
                var bad = 0
                var count = 0
                for start in valid.sorted() {
                    for end in valid.sorted() where end >= start {
                        count += 1
                        let input = NSRange(location: start, length: end - start)
                        guard let edit = MarkdownEditing.apply(command, to: source, selection: input) else { continue }
                        proposed += 1
                        let range = edit.replacementRange
                        precondition(range.fits(inUTF16Length: original.count))
                        precondition(valid.contains(range.location) && valid.contains(NSMaxRange(range)))
                        var units = original
                        units.replaceSubrange(range.location..<NSMaxRange(range), with: edit.replacementString.utf16)
                        let text = String(decoding: units, as: UTF16.self)
                        precondition(text.utf16.elementsEqual(units))
                        let positions = boundaries(text)
                        let selection = edit.newSelection
                        if CommandLine.arguments.contains("--edits") {
                            print(["edit", String(index), name, String(start), String(end),
                                   String(range.location), String(range.length), edit.replacementString.debugDescription,
                                   String(selection.location), String(selection.length)].joined(separator: "\t"))
                        }
                        let crossedLine = command == .format(.quote) && selection.location < range.location
                        if crossedLine || !positions.contains(selection.location) || !positions.contains(NSMaxRange(selection)) {
                            if bad == 0 {
                                print("example\t\(index)\t\(name)\t\(input)\t\(selection)\t\(source.debugDescription)\t\(text.debugDescription)")
                            }
                            bad += 1
                        }
                    }
                }
                print("counts\t\(index)\t\(name)\t\(count)\t\(proposed)\t\(bad)")
            }
        }
    }
}
