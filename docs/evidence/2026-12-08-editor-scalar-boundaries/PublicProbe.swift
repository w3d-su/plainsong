import Foundation

@main
enum PublicProbe {
    static func main() {
        let original = "前😀後"
        let commands: [(String, MarkdownEditCommand)] = [
            ("inline", .format(.insertInlineMath)), ("display", .format(.insertDisplayMath)),
            ("bold", .format(.bold)), ("pair", .type("(", fileKind: .markdown)),
        ]
        for (label, command) in commands {
            for range in [NSRange(location: 1, length: 2), NSRange(location: 2, length: 0),
                          NSRange(location: 1, length: 1), NSRange(location: 2, length: 1)] {
                let storage = NSMutableAttributedString(string: original)
                let edit = MarkdownEditing.apply(command, in: storage, selection: range)
                precondition(edit == MarkdownEditing.apply(command, to: original, selection: range))
                guard let edit else {
                    print("\(label)\t\(range.location),\(range.length)\trefused")
                    continue
                }
                storage.replaceCharacters(in: edit.replacementRange, with: edit.replacementString)
                let units = (0..<storage.length).map { storage.mutableString.character(at: $0) }
                let decoded = String(decoding: units, as: UTF16.self)
                print("\(label)\t\(range.location),\(range.length)\t\(String(reflecting: decoded))\t\(decoded.utf16.elementsEqual(units))")
            }
        }
    }
}
