import Foundation
import MarkdownCore

let engine = CompletionEngine()
var seed: UInt64 = 7
func random(_ count: Int) -> Int {
    seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return Int((seed >> 32) % UInt64(count))
}

func check(_ text: String, _ workspace: CompletionWorkspace, _ cursor: Int? = nil) {
    let items = engine.complete(text: text, cursor: cursor ?? text.utf16.count, workspace: workspace)
    print(items.map { item in
        let identity = [item.kind.rawValue, item.id, item.label, item.insertText, item.detail ?? "~",
                        String(item.replacementRange.location), String(item.replacementRange.length)]
        return identity.joined(separator: "\t")
    }.joined(separator: "\u{1F}"))
}

let parts = ["a", "A", "b", "é", "e\u{301}", "Z", "ß", "界", "123", "1", "2", "#", "🙂", "🧑🏽‍💻", ".",
             "Σ", "Ü", "u\u{308}", " ", "🚦", "001", "İ", "ab", "za", "ca", "pic", "臺灣", "타", "🙂", "🥳"]
let queries = ["", "a", "b", "a1", "é", "e\u{301}", "À", "🙂", "É", "1", "ß", "zz", "no", "Z", "#", "Z2"]
for iteration in 0 ..< 60 {
    let paths = (0 ..< [0, 1, 49, 50, 51, 101, 201, 421][iteration % 8]).map { _ in
        (0 ..< (1 + random(6))).map { _ in parts[random(parts.count)] }.joined() + ".md"
    }
    let images = Array(paths.suffix(77).reversed())
    let anchors = paths.prefix(60).map { "#" + $0 }
    let recents = paths.isEmpty ? [] : (0 ..< random(331)).map { _ in
        ["filePath:", "imagePath:", "headingAnchor:#"][random(3)] + paths[random(paths.count)]
    }
    let workspace = CompletionWorkspace(currentFilePath: "doc.mdx", markdownFilePaths: paths,
                                        imageFilePaths: images, currentFileHeadingAnchors: anchors,
                                        frontmatterKeys: ["one", "date", "summary"], componentNames: ["Card", "图"],
                                        recentlyUsedCompletionIDs: recents)
    for prefix in ["[label](", "![x](", "🚦\r\n[中文](./", "🧑🏽‍💻\r![](./"] {
        for query in queries {
            check(prefix + query, workspace)
        }
    }
    for prefix in ["", "🙂\r\n", "字\n", "👋🏼\r", "###\n  "] {
        for suffix in ["", "#", ">", "```sw", "~~~", "🙂 :ro", "🧑🏽‍💻 :th", "<", "<C", "123", "  -", "  \u{301}#"] {
            check(prefix + suffix, workspace)
        }
    }
    for key in ["", "da", "t", "s", "su", "x"] {
        check("---\r\n  \(key)\r\n---", workspace, 7 + key.utf16.count)
    }
}
