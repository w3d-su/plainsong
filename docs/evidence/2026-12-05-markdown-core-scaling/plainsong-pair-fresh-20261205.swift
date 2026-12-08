import Foundation

@main
enum FreshTypingMeasurement {
    static func main() {
        for repeats in [32, 8_192, 262_144] {
            for location in [0, repeats * 3] {
                let base = String(repeating: "a茶🫖", count: repeats)
                let selection = NSRange(location: location, length: 0)
                var elapsed: [Double] = []
                for version in 0 ..< 13 {
                    let document = base + String(version)
                    let start = DispatchTime.now().uptimeNanoseconds
                    let edit = MarkdownEditing.apply(.type("(", fileKind: .markdown), to: document, selection: selection)
                    let end = DispatchTime.now().uptimeNanoseconds
                    precondition(edit?.replacementRange == selection && edit?.replacementString == "()")
                    precondition(edit?.newSelection == NSRange(location: location + 1, length: 0))
                    if version > 0 { elapsed.append(Double(end - start) / 1_000) }
                }
                print(repeats, location, elapsed.map { String(format: "%.3f", $0) }.joined(separator: ","))
            }
        }
    }
}
