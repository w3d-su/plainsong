import Foundation
import MarkdownCore
import WorkspaceKit

func measure(_ name: String, _ operation: () -> some Equatable) {
    let expected = operation()
    for sample in 0 ..< 6 {
        let start = DispatchTime.now().uptimeNanoseconds
        let result = operation()
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        precondition(result == expected)
        if sample > 0 { print("\(name)\t\(sample)\t\(elapsed)") }
    }
}

let fixture = try String(contentsOfFile: "Fixtures/large-1mb.md", encoding: .utf8)
let prose = String(repeating: "Paragraph with a link [a](b) and inline *emphasis*.\n\n", count: 20000)
let header = "import Card, {Title as Heading, type Props} from './ui'\n<Ca\n"
let engine = CompletionEngine()
let provider = CompletionWorkspaceProvider()
let cursor = header.utf16.count - 1

for (name, body) in [("short", "Hello"), ("fixture", fixture), ("prose", prose)] {
    let text = header + body
    let workspace = CompletionWorkspace(currentFilePath: "page.mdx")
    let base = CompletionWorkspaceBase(currentFilePath: "page.mdx", currentFileKind: .mdx,
                                       markdownFilePaths: [], imageFilePaths: [], frontmatterKeys: [])
    precondition(MDXImportParser.componentNames(in: text) == ["Card", "Heading"])
    precondition(engine.complete(text: text, cursor: cursor, workspace: workspace).map(\.label) == ["Card"])
    measure("imports-\(name)") { MDXImportParser.componentNames(in: text) }
    measure("component-\(name)") { engine.complete(text: text, cursor: cursor, workspace: workspace) }
    measure("refresh-\(name)") { provider.workspace(base: base, currentText: text) }
    let end = header + body + "\n<Ca"
    let last = end.utf16.count
    precondition(engine.complete(text: end, cursor: last, workspace: workspace).map(\.label) == ["Card"])
    measure("end-\(name)") { engine.complete(text: end, cursor: last, workspace: workspace) }
}

for count in [20, 10000] {
    let paths = (0 ..< count).map { "posts/\(($0 * 7919) % count).md" }
    let workspace = CompletionWorkspace(markdownFilePaths: paths, recentlyUsedCompletionIDs: ["filePath:posts/7.md"])
    for query in ["", "po", "ps7", "none"] {
        let text = "[link](./\(query)"
        let cursor = text.utf16.count
        let matches = engine.complete(text: text, cursor: cursor, workspace: workspace)
        if query == "none" {
            precondition(matches.isEmpty)
        } else {
            precondition(matches.first?.label == "./posts/7.md")
        }
        measure("paths-\(count)-\(query)") {
            engine.complete(text: text, cursor: cursor, workspace: workspace)
        }
    }
}
