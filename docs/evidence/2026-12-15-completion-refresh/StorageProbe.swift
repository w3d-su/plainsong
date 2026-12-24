import AppKit
import MarkdownCore

let header = "import Card, {Title as Heading, type Props} from './ui'\n<Ca\n"
let native = try header + String(contentsOfFile: "Fixtures/large-1mb.md", encoding: .utf8)
let storage = NSTextStorage(string: native)
let bridged = storage.string
let engine = CompletionEngine()
let workspace = CompletionWorkspace(currentFilePath: "page.mdx")
let cursor = header.utf16.count - 1
let expected = engine.complete(text: native, cursor: cursor, workspace: workspace)
precondition(expected.map(\.label) == ["Card"])
precondition(native.utf8.withContiguousStorageIfAvailable { $0.count } != nil)
precondition(bridged.utf8.withContiguousStorageIfAvailable { $0.count } == nil)
precondition(CFStringGetCharactersPtr(bridged as CFString) == nil)

for round in 0 ... 10 {
    for (name, text) in [("storage", bridged), ("native", native), ("native", native), ("storage", bridged)] {
        let start = DispatchTime.now().uptimeNanoseconds
        let result = engine.complete(text: text, cursor: cursor, workspace: workspace)
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        precondition(result == expected)
        if round > 0 { print("\(round)\t\(name)\t\(elapsed)") }
    }
}
