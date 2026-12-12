import Foundation
import MarkdownCore

struct Document: Decodable {
    let source: String
    let mdx: Bool
}

struct Result: Encodable {
    let operation: String
    let converted: String
    let offsets: [Int]
    let idempotent: Bool
}

let decoder = JSONDecoder()
let encoder = JSONEncoder()
while let line = readLine() {
    let document = try decoder.decode(Document.self, from: Data(line.utf8))
    let kind: FileKind = document.mdx ? .mdx : .markdown
    let results = LineBreakConversionOperation.allCases.map { operation in
        let plan = LineBreakConverter.convert(operation, in: document.source, fileKind: kind)
        let converted = plan.applied(to: document.source)
        return Result(
            operation: String(describing: operation),
            converted: converted,
            offsets: plan.edits.map(\.range.location),
            idempotent: LineBreakConverter.convert(operation, in: converted, fileKind: kind).isEmpty
        )
    }
    try print(String(decoding: encoder.encode(results), as: UTF8.self))
}
