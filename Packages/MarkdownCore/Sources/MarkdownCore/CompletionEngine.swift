import Foundation

public struct CompletionWorkspace: Equatable, Sendable {
    public var currentFilePath: String?, markdownFilePaths: [String], imageFilePaths: [String]
    public var currentFileHeadingAnchors: [String], frontmatterKeys: [String]
    public var componentNames: [String], recentlyUsedCompletionIDs: [String]

    public init(
        currentFilePath: String? = nil, markdownFilePaths: [String] = [], imageFilePaths: [String] = [],
        currentFileHeadingAnchors: [String] = [], frontmatterKeys: [String] = [],
        componentNames: [String] = [], recentlyUsedCompletionIDs: [String] = []
    ) {
        self.currentFilePath = currentFilePath; self.markdownFilePaths = markdownFilePaths
        self.imageFilePaths = imageFilePaths; self.currentFileHeadingAnchors = currentFileHeadingAnchors
        self.frontmatterKeys = frontmatterKeys; self.componentNames = componentNames
        self.recentlyUsedCompletionIDs = recentlyUsedCompletionIDs
    }

    public static let empty = CompletionWorkspace()
}

public struct Completion: Equatable, Identifiable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case snippet, language, filePath, imagePath, headingAnchor, emoji, frontmatterKey, component
    }

    public let id: String, label: String, insertText: String, detail: String?, kind: Kind, replacementRange: NSRange

    public init(
        id: String? = nil, label: String, insertText: String,
        detail: String? = nil, kind: Kind, replacementRange: NSRange
    ) {
        self.id = id ?? "\(kind.rawValue):\(insertText)"; self.label = label; self.insertText = insertText
        self.detail = detail; self.kind = kind; self.replacementRange = replacementRange
    }
}

public struct CompletionEngine: Sendable {
    private struct Candidate { let item: Completion; let key: String; let order: Int }
    private struct Scored { let item: Completion; let score: Int; let order: Int }

    private static let languageIDs = [
        "swift", "ts", "tsx", "js", "jsx", "python", "mermaid", "bash", "zsh", "json",
        "yaml", "html", "css", "go", "rust", "sql", "diff", "text",
    ]
    private static let emojiShortcodes = [
        ("smile", "😄"), ("smiley", "😃"), ("sparkles", "✨"), ("heart", "❤️"),
        ("thumbsup", "👍"), ("warning", "⚠️"), ("rocket", "🚀"), ("white_check_mark", "✅"),
    ]
    private static let builtInFrontmatterKeys = ["title", "description", "date", "tags", "draft", "slug"]
    private static let snippets = [
        ("Heading 1", "# "), ("Heading 2", "## "), ("Heading 3", "### "),
        ("Block Quote", "> "), ("Bullet List", "- "), ("Task Item", "- [ ] "),
        ("Table", "| Column | Column |\n| --- | --- |\n|  |  |"),
        ("Fenced Code Block", "```\n\n```"),
        ("Frontmatter Block", "---\ntitle: \ndescription: \ndate: \ntags: []\ndraft: false\nslug: \n---\n\n"),
    ]

    public init() {}

    public func complete(text: String, cursor: Int, workspace: CompletionWorkspace) -> [Completion] {
        let storage = text as NSString, cursor = min(max(cursor, 0), storage.length)
        let line = MarkdownTextEditingSupport.line(containing: cursor, in: storage)
        let linePrefix = storage.slice(line.range.location, max(0, cursor - line.range.location))
        let indent = MarkdownTextEditingSupport.leadingWhitespaceLength(in: linePrefix)
        let trimmed = linePrefix[linePrefix.utf16.index(linePrefix.utf16.startIndex, offsetBy: indent)...]
        let lineStart = line.range.location
        if let fm = MarkdownFenceScanner.frontmatter(in: text), fm.format == .yaml,
           cursor >= fm.contentRange.location, cursor < NSMaxRange(fm.contentRange)
        {
            guard !trimmed.contains(":"),
                  trimmed.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else { return [] }
            let range = NSRange(lineStart + indent, cursor - lineStart - indent)
            return rankSimple(
                unique(Self.builtInFrontmatterKeys + workspace.frontmatterKeys),
                .frontmatterKey,
                String(trimmed),
                range,
                workspace
            ) { "\($0): " }
        }
        if let first = trimmed.first, first == "`" || first == "~" {
            let cnt = trimmed.prefix { $0 == first }.count
            let query = String(trimmed.dropFirst(cnt))
            if cnt >= 3, !query.contains(where: \.isWhitespace), !(first == "`" && query.contains("`")),
               MarkdownFenceScanner.openFence(in: text, before: lineStart, indentation: .anyWhitespace) == nil
            {
                return rankSimple(
                    Self.languageIDs,
                    .language,
                    query,
                    NSRange(lineStart + indent + cnt, cursor - lineStart - indent - cnt),
                    workspace
                )
            }
        }
        if MarkdownFenceScanner.openFence(in: text, before: lineStart, indentation: .anyWhitespace) != nil { return [] }
        if let res = inlineCompletions(
            text: text,
            prefix: linePrefix,
            lineStart: lineStart,
            cursor: cursor,
            workspace: workspace
        ) {
            return res
        }
        guard trimmed.isEmpty || trimmed.allSatisfy({ "#>-".contains($0) }) else { return [] }
        return snippetCompletions(
            query: String(trimmed),
            range: NSRange(lineStart + indent, cursor - lineStart - indent),
            workspace: workspace
        )
    }

    private func inlineCompletions(
        text: String, prefix: String, lineStart: Int, cursor: Int, workspace: CompletionWorkspace
    ) -> [Completion]? {
        if let bp = prefix.range(of: "](", options: .backwards) {
            let query = String(prefix[bp.upperBound...])
            if !query.contains(where: { $0.isWhitespace || $0 == ")" }) {
                let qLen = (query as NSString).length, dotSlash = query.hasPrefix("./")
                return destinationCompletions(
                    isImage: isImageDest(prefix[..<bp.lowerBound]), dotSlash: dotSlash,
                    query: dotSlash ? String(query.dropFirst(2)) : query, range: NSRange(cursor - qLen, qLen),
                    workspace: workspace
                )
            }
        }
        if let colon = prefix.range(of: ":", options: .backwards),
           colon.lowerBound == prefix.startIndex || prefix[prefix.index(before: colon.lowerBound)].isWhitespace
        {
            let query = String(prefix[colon.upperBound...])
            if query.count >= 2,
               query.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "+" })
            {
                let loc = lineStart + (String(prefix[..<colon.lowerBound]) as NSString).length
                let rng = NSRange(loc, cursor - loc)
                return ranked(Self.emojiShortcodes.enumerated().map {
                    Candidate(
                        item: Completion(id: "emoji:\($1.0)", label: ":\($1.0):", insertText: $1.1, kind: .emoji,
                                         replacementRange: rng),
                        key: $1.0,
                        order: $0
                    )
                }, query: query, workspace: workspace)
            }
        }
        let isMDX = workspace.currentFilePath
            .flatMap { FileKind(fileExtension: ($0 as NSString).pathExtension) } == .mdx
        if isMDX, let open = prefix.range(of: "<", options: .backwards) {
            let query = String(prefix[open.upperBound...])
            if !query.hasPrefix("/"), query.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }) {
                let loc = lineStart + (String(prefix[..<open.upperBound]) as NSString).length
                return rankSimple(
                    unique(workspace.componentNames + MDXImportParser.componentNames(in: text)),
                    .component,
                    query,
                    NSRange(loc, cursor - loc),
                    workspace
                )
            }
        }
        return nil
    }

    private func isImageDest(_ before: Substring) -> Bool {
        var depth = 1, idx = before.endIndex
        while idx > before.startIndex {
            idx = before.index(before: idx)
            if before[idx] == "]" {
                depth += 1
            } else if before[idx] == "[" {
                depth -= 1
                if depth == 0 { return idx > before.startIndex && before[before.index(before: idx)] == "!" }
            }
        }
        return false
    }

    private func destinationCompletions(
        isImage: Bool, dotSlash: Bool, query: String, range: NSRange, workspace: CompletionWorkspace
    ) -> [Completion] {
        let paths = (isImage ? [] : workspace.markdownFilePaths.map { ($0, Completion.Kind.filePath) })
            + workspace.imageFilePaths.map { ($0, Completion.Kind.imagePath) }
        var candidates = paths.enumerated().map { idx, entry -> Candidate in
            let disp = dotSlash ? "./\(entry.0)" : entry.0
            return Candidate(
                item: Completion(id: "\(entry.1.rawValue):\(entry.0)", label: disp, insertText: disp, kind: entry.1,
                                 replacementRange: range),
                key: entry.0,
                order: idx
            )
        }
        if !isImage {
            let base = candidates.count
            candidates += workspace.currentFileHeadingAnchors.enumerated().map {
                Candidate(
                    item: Completion(label: $1, insertText: $1, kind: .headingAnchor, replacementRange: range),
                    key: $1,
                    order: base + $0
                )
            }
        }
        return ranked(candidates, query: query, workspace: workspace)
    }

    private func rankSimple(
        _ items: [String], _ kind: Completion.Kind, _ query: String, _ range: NSRange,
        _ workspace: CompletionWorkspace, insert: (String) -> String = { $0 }
    ) -> [Completion] {
        ranked(items.enumerated().map {
            Candidate(
                item: Completion(label: $1, insertText: insert($1), kind: kind, replacementRange: range),
                key: $1,
                order: $0
            )
        }, query: query, workspace: workspace)
    }

    private func snippetCompletions(query: String, range: NSRange, workspace: CompletionWorkspace) -> [Completion] {
        let items = range.location > 0 ? Self.snippets.filter { $0.0 != "Frontmatter Block" } : Self.snippets
        let recents = recentIDMap(workspace)
        return items.enumerated().map { order, snip -> Scored in
            let item = Completion(
                label: snip.0,
                insertText: snip.1,
                detail: "Markdown snippet",
                kind: .snippet,
                replacementRange: range
            )
            let boost = (!query.isEmpty && snip.1.hasPrefix(query) ? 1000 : 0) +
                (recents[item.id].map { max(0, 250 - $0) } ?? 0)
            return Scored(item: item, score: boost, order: order)
        }
        .sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
        .map(\.item)
    }

    private func ranked(_ candidates: [Candidate], query: String, workspace: CompletionWorkspace) -> [Completion] {
        let norm = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), recents = recentIDMap(workspace)
        return candidates.compactMap { entry -> Scored? in
            let base: Int
            if norm.isEmpty {
                base = 1000
            } else {
                let text = entry.key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if text.hasPrefix(norm) {
                    base = 2000
                } else if fuzzyMatches(query: norm, candidate: text) {
                    base = 1000
                } else { return nil }
            }
            return Scored(
                item: entry.item,
                score: base + (recents[entry.item.id].map { max(0, 250 - $0) } ?? 0),
                order: entry.order
            )
        }
        .sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.item.label != rhs.item.label {
                return lhs.item.label.localizedStandardCompare(rhs.item.label) == .orderedAscending
            }
            return lhs.order < rhs.order
        }
        .prefix(50).map(\.item)
    }

    private func recentIDMap(_ workspace: CompletionWorkspace) -> [String: Int] {
        var ranks: [String: Int] = [:]
        for (rank, id) in workspace.recentlyUsedCompletionIDs.enumerated() where ranks[id] == nil {
            ranks[id] = rank
        }
        return ranks
    }

    private func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []; return values
            .filter { seen.insert($0).inserted }
    }

    private func fuzzyMatches(query: String, candidate: String) -> Bool {
        var idx = candidate.startIndex
        for ch in query {
            guard let found = candidate[idx...].firstIndex(of: ch) else { return false }
            idx = candidate.index(after: found)
        }
        return true
    }
}
