import Foundation

@main
enum PairingParity {
    static func main() {
        let inputs = ["", "_", "`", "\"", "*", "(", ")", "[", "]", "{", "}", "<", ">", "a", "**", "🫖", "e\u{301}"]
        let documents = ["", "\"_`)]}>", "a茶🍵z", "e\u{301}\r\n👩🏽‍💻", "\u{feff}a\u{2028}(b)\u{2029}", "<x>{🍵}</x>"]
        for (number, text) in documents.enumerated() {
            let storage = NSMutableAttributedString(string: text)
            for kind in [FileKind.markdown, .mdx] {
                for (index, input) in inputs.enumerated() {
                    let command = MarkdownEditCommand.type(input, fileKind: kind)
                    for start in 0 ... storage.length {
                        for end in start ... storage.length {
                            let range = NSRange(location: start, length: end - start)
                            let edit = MarkdownEditing.apply(command, to: text, selection: range)
                            #if STORAGE
                            precondition(MarkdownEditing.apply(command, in: storage, selection: range) == edit)
                            #endif
                            let key = "\(number) \(kind) \(index) \(start) \(end)"
                            if let edit {
                                let replacement = Data(edit.replacementString.utf8).base64EncodedString()
                                print(key, edit.replacementRange.location, edit.replacementRange.length,
                                      replacement, edit.newSelection.location, edit.newSelection.length)
                            } else {
                                print(key, "native")
                            }
                        }
                    }
                }
            }
        }
    }
}
