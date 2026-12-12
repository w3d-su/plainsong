import Foundation

@main
enum Probe {
    static func main() {
        let source = String(repeating: "abc茶😀e\u{301}\n", count: 65_536)
        let storage = NSMutableAttributedString(string: source)
        let length = storage.length
        for useStorage in [true, false] {
            for (position, offset) in [("start", 0), ("middle", length / 2), ("end", length)] {
                let selection = NSRange(location: offset, length: 0)
                for input in ["(", "a"] {
                    let command = MarkdownEditCommand.type(input, fileKind: .markdown)
                    for sample in 0..<4 {
                        var successes = 0
                        let start = DispatchTime.now()
                        for _ in 0..<128 {
                            let edit = useStorage
                                ? MarkdownEditing.apply(command, in: storage, selection: selection)
                                : MarkdownEditing.apply(command, to: source, selection: selection)
                            if edit != nil { successes += 1 }
                        }
                        let elapsed = DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds
                        precondition(successes == (input == "(" ? 128 : 0))
                        print("\(useStorage ? "storage" : "string")\t\(position)\t\(input)\t\(sample)\t\(elapsed)")
                    }
                }
            }
        }
    }
}
