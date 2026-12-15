import Foundation
import MarkdownCore

if CommandLine.arguments.dropFirst().first == "--anchors" {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    let titles = try JSONDecoder().decode([String].self, from: data)
    let text = titles.enumerated().map { index, title in
        String(repeating: " ", count: index % 4) + String(repeating: "#", count: index % 6 + 1) + " " + title
    }.joined(separator: "\r\n")
    let anchors = CompletionDocument(text: text, fileKind: .markdown).headingAnchors
    try FileHandle.standardOutput.write(JSONEncoder().encode(anchors))
    exit(0)
}

let tokens = [
    "\u{FEFF}",
    "\n",
    "\r",
    "\r\n",
    " ",
    "\t",
    "#",
    "###",
    "——",
    "---",
    "+++",
    "```",
    "~~~",
    "[",
    "](",
    "![",
    ":",
    "<",
    ">",
    "import ",
    "from ",
    " as ",
    "type ",
    "*",
    "'",
    "\"",
    "{",
    "}",
    ",",
    "(",
    ")",
    "🚦",
    "🧑🏽‍💻",
    "字",
    "A",
    "é",
    "\u{301}",
    "A\u{308}",
    "\u{2028}",
    "ß",
    "🇨🇦",
    " ",
]
var seed: UInt64 = 123
func next(_ upper: Int) -> Int {
    seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return Int((seed >> 32) % UInt64(upper))
}

let engine = CompletionEngine()
var queries = 0
for iteration in 0 ..< 10000 {
    let prefix = ["", "import ", "---\n", "\u{FEFF}# ", "~~~\r", "```", "\u{301}#"][iteration % 7]
    let text = prefix + (0 ..< next(36)).map { _ in tokens[next(tokens.count)] }.joined()
    let count = text.utf16.count
    let document = CompletionDocument(text: text, fileKind: .mdx)
    precondition(document.componentNames == MDXImportParser.componentNames(in: text))
    let anchors = document.headingAnchors.map { Array($0.utf8) }
    precondition(anchors.count == Set(anchors).count)
    let workspace = CompletionWorkspace(currentFilePath: "example.mdx", markdownFilePaths: ["a.md", "b.md"],
                                        imageFilePaths: ["b.gif"], currentFileHeadingAnchors: document.headingAnchors,
                                        componentNames: document.componentNames)
    for location in [Int.min, -1, 0, count, count + 1, NSNotFound, next(count + 1), next(count + 1)] {
        queries += 1
        let result = engine.complete(text: text, cursor: location, workspace: workspace)
        precondition(result.count <= 50)
        for item in result {
            precondition(item.replacementRange.location >= 0 && item.replacementRange.length >= 0)
            precondition(NSMaxRange(item.replacementRange) == max(0, min(location, count)))
        }
    }
}

print(queries, "checked queries")
