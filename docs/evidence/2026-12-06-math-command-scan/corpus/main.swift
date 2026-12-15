import CryptoKit
import Foundation

let fixtures = URL(fileURLWithPath: CommandLine.arguments[1])
for file in ["math-edge-cases.md", "math-dense-100kb.md", "perf-500kb.md", "large-1mb.md"] {
    let text = try String(contentsOf: fixtures.appendingPathComponent(file), encoding: .utf8)
    let size = text.utf16.count
    for (position, offset) in [("start", 0), ("middle", size / 2), ("end", size)] {
        let selection = NSRange(location: offset, length: 0)
        for command in ["inline", "display"] {
            for sample in 0 ..< 4 {
                let begin = DispatchTime.now().uptimeNanoseconds
                let edit = command == "inline"
                    ? MathEditing.insertInlineMath(in: text, selection: selection, fileKind: .markdown)
                    : MathEditing.insertDisplayMath(in: text, selection: selection, fileKind: .markdown)
                let elapsed = DispatchTime.now().uptimeNanoseconds - begin
                let result = edit.map { change in
                    let digest = SHA256.hash(data: Data(change.replacementString.utf8))
                    let hash = digest.map { String(format: "%02x", $0) }.joined()
                    let replacement = change.replacementRange
                    let selection = change.newSelection
                    let offsets = [replacement.location, replacement.length, selection.location, selection.length]
                    return offsets.map(String.init).joined(separator: ",") + "," + hash
                } ?? "refused"
                print("\(file)\t\(position)\t\(command)\t\(sample)\t\(result)\t\(elapsed)")
            }
        }
    }
}
