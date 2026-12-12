import Foundation
import MarkdownCore

@main
enum FrontmatterBodyProbe {
    @MainActor
    static func main() {
        for ending in ["\n", "\r\n", "\r"] {
            let prefix = "---\(ending)title: 編輯\(ending)---\(ending)"
            for size in [4096, 1_048_576] {
                let body = String(repeating: "文章", count: size / 6)
                let documents = [prefix + body + "a", prefix + body + "b"]
                let memo = FrontmatterParseMemo()
                precondition(memo.update(text: documents[0]))
                for _ in 0 ..< 5 {
                    let start = DispatchTime.now().uptimeNanoseconds
                    for index in 1 ... 100 {
                        precondition(!memo.update(text: documents[index % 2]))
                    }
                    let elapsed = DispatchTime.now().uptimeNanoseconds - start
                    precondition(memo.result.block?.fields.first?.value == .string("編輯"))
                    print(ending.debugDescription, size, Double(elapsed) / 100_000, memo.parseCount)
                }
            }
        }
    }
}
