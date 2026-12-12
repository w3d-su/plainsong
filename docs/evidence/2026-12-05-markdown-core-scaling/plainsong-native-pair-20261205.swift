import Foundation

@main
enum StoragePairingProbe {
    static func main() {
        for repeats in [32, 8_192, 262_144] {
            let base = String(repeating: "a茶🫖", count: repeats)
            for caret in [0, repeats * 3, base.utf16.count] {
                let storage = NSMutableAttributedString(string: base + "x")
                let selection = NSRange(location: caret, length: 0)
                let finalCharacter = NSRange(location: storage.length - 1, length: 1)
                var times: [Double] = []
                for version in 0 ..< 13 {
                    storage.replaceCharacters(in: finalCharacter, with: version.isMultiple(of: 2) ? "y" : "z")
                    let start = DispatchTime.now().uptimeNanoseconds
                    #if STORAGE
                    let edit = MarkdownEditing.apply(.type("(", fileKind: .markdown), in: storage, selection: selection)
                    #else
                    let edit = MarkdownEditing.apply(.type("(", fileKind: .markdown), to: storage.string, selection: selection)
                    #endif
                    let end = DispatchTime.now().uptimeNanoseconds
                    precondition(edit?.replacementRange == selection && edit?.replacementString == "()")
                    precondition(edit?.newSelection == NSRange(location: caret + 1, length: 0))
                    if version > 0 { times.append(Double(end - start) / 1_000) }
                }
                print(repeats, caret, times.map { String(format: "%.3f", $0) }.joined(separator: ","))
            }
        }
    }
}
