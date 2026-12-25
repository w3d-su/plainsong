import Foundation

public struct CompletionWorkspace: Equatable, Sendable {
    public var currentFilePath: String?
    public var markdownFilePaths: [String]
    public var imageFilePaths: [String]
    public var currentFileHeadingAnchors: [String]
    public var frontmatterKeys: [String]
    public var componentNames: [String]
    public var recentlyUsedCompletionIDs: [String]

    public init(
        currentFilePath: String? = nil,
        markdownFilePaths: [String] = [],
        imageFilePaths: [String] = [],
        currentFileHeadingAnchors: [String] = [],
        frontmatterKeys: [String] = [],
        componentNames: [String] = [],
        recentlyUsedCompletionIDs: [String] = []
    ) {
        self.currentFilePath = currentFilePath
        self.markdownFilePaths = markdownFilePaths
        self.imageFilePaths = imageFilePaths
        self.currentFileHeadingAnchors = currentFileHeadingAnchors
        self.frontmatterKeys = frontmatterKeys
        self.componentNames = componentNames
        self.recentlyUsedCompletionIDs = recentlyUsedCompletionIDs
    }

    public static let empty = CompletionWorkspace()

    var currentFileKind: FileKind {
        currentFilePath.flatMap { FileKind(fileExtension: ($0 as NSString).pathExtension) } ?? .markdown
    }
}

public struct Completion: Equatable, Identifiable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case snippet, language, filePath, imagePath, headingAnchor, emoji, frontmatterKey, component
    }

    public let id: String
    public let label: String
    public let insertText: String
    public let detail: String?
    public let kind: Kind
    public let replacementRange: NSRange

    public init(
        id: String? = nil,
        label: String,
        insertText: String,
        detail: String? = nil,
        kind: Kind,
        replacementRange: NSRange
    ) {
        self.id = id ?? "\(kind.rawValue):\(insertText)"
        self.label = label
        self.insertText = insertText
        self.detail = detail
        self.kind = kind
        self.replacementRange = replacementRange
    }
}

public struct CompletionEngine: Sendable {
    public init() {}

    public func complete(text: String, cursor: Int, workspace: CompletionWorkspace) -> [Completion] {
        let cursor = min(max(cursor, 0), (text as NSString).length)
        let line = MarkdownTextEditingSupport.line(containing: cursor, in: text)
        let prefixRange = NSRange(location: line.range.location, length: max(0, cursor - line.range.location))
        let linePrefix = MarkdownTextEditingSupport.substring(prefixRange, in: text)

        if let frontmatterContext = frontmatterKeyContext(text: text, line: line, linePrefix: linePrefix, cursor: cursor) {
            return frontmatterCompletions(context: frontmatterContext, workspace: workspace)
        }
        if isInsideFrontmatter(text: text, cursor: cursor) { return [] }
        if let fenceContext = fenceInfoContext(in: text, linePrefix: linePrefix, lineStart: line.range.location, cursor: cursor) {
            return languageCompletions(context: fenceContext, workspace: workspace)
        }
        if MarkdownFenceScanner.openFence(in: text, before: line.range.location, indentation: .anyWhitespace) != nil {
            return []
        }
        if let destination = destinationContext(in: linePrefix, cursor: cursor) {
            return destination.isImage
                ? imageCompletions(context: destination, workspace: workspace)
                : linkCompletions(context: destination, workspace: workspace)
        }
        if let emoji = emojiContext(in: linePrefix, lineStart: line.range.location, cursor: cursor) {
            return emojiCompletions(context: emoji, workspace: workspace)
        }
        if let component = componentContext(linePrefix: linePrefix, lineStart: line.range.location, cursor: cursor, workspace: workspace) {
            return componentCompletions(context: component, text: text, workspace: workspace)
        }
        if let snippet = lineStartContext(line: line, linePrefix: linePrefix, cursor: cursor) {
            return snippetCompletions(context: snippet, workspace: workspace)
        }
        return []
    }
}

private struct CompletionContext { let query: String; let replacementRange: NSRange }
private struct DestinationContext {
    let matchQuery: String; let replacementRange: NSRange; let prefixesDotSlash: Bool; let isImage: Bool
}
private struct RankedCompletion { let completion: Completion; let matchText: String; let order: Int }

private extension CompletionEngine {
    static let languageIDs = [
        "swift", "ts", "tsx", "js", "jsx", "python", "mermaid", "bash", "zsh", "json",
        "yaml", "html", "css", "go", "rust", "sql", "diff", "text",
    ]
    static let emojiShortcodes: [(name: String, character: String)] = [
        ("smile", "😄"), ("smiley", "😃"), ("sparkles", "✨"), ("heart", "❤️"),
        ("thumbsup", "👍"), ("warning", "⚠️"), ("rocket", "🚀"), ("white_check_mark", "✅"),
    ]
    static let builtInFrontmatterKeys = ["title", "description", "date", "tags", "draft", "slug"]
    static let snippets: [(label: String, insertText: String)] = [
        ("Heading 1", "# "), ("Heading 2", "## "), ("Heading 3", "### "),
        ("Block Quote", "> "), ("Bullet List", "- "), ("Task Item", "- [ ] "),
        ("Table", "| Column | Column |\n| --- | --- |\n|  |  |"),
        ("Fenced Code Block", "```\n\n```"),
        ("Frontmatter Block", "---\ntitle: \ndescription: \ndate: \ntags: []\ndraft: false\nslug: \n---\n\n"),
    ]

    static func index(afterLeadingWhitespace leadingWhitespace: Int, in linePrefix: String) -> String.Index {
        linePrefix.utf16.index(linePrefix.utf16.startIndex, offsetBy: leadingWhitespace)
    }

    func destinationContext(in linePrefix: String, cursor: Int) -> DestinationContext? {
        guard let bracketParen = linePrefix.range(of: "](", options: .backwards) else { return nil }
        let beforeBracket = linePrefix[..<bracketParen.lowerBound]
        let query = String(linePrefix[bracketParen.upperBound...])
        guard !query.contains(where: { $0.isWhitespace || $0 == ")" }) else { return nil }
        let queryLength = MarkdownTextEditingSupport.utf16Length(query)
        let prefixesDotSlash = query.hasPrefix("./")
        return DestinationContext(
            matchQuery: prefixesDotSlash ? String(query.dropFirst(2)) : query,
            replacementRange: NSRange(location: cursor - queryLength, length: queryLength),
            prefixesDotSlash: prefixesDotSlash,
            isImage: isImageDestination(beforeBracket: beforeBracket)
        )
    }

    /// Walks backward tracking balanced `[...]` brackets so `![alt [v2]](` recognizes the leading `!`.
    func isImageDestination(beforeBracket: Substring) -> Bool {
        var depth = 1
        var index = beforeBracket.endIndex
        while index > beforeBracket.startIndex {
            index = beforeBracket.index(before: index)
            let ch = beforeBracket[index]
            if ch == "]" {
                depth += 1
            } else if ch == "[" {
                depth -= 1
                if depth == 0 {
                    guard index > beforeBracket.startIndex else { return false }
                    return beforeBracket[beforeBracket.index(before: index)] == "!"
                }
            }
        }
        return false
    }

    func emojiContext(in linePrefix: String, lineStart: Int, cursor: Int) -> CompletionContext? {
        guard let colon = linePrefix.range(of: ":", options: .backwards) else { return nil }
        if colon.lowerBound > linePrefix.startIndex {
            let preceding = linePrefix[linePrefix.index(before: colon.lowerBound)]
            guard preceding.isWhitespace else { return nil }
        }
        let query = String(linePrefix[colon.upperBound...])
        guard query.count >= 2,
              query.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "+" })
        else { return nil }
        let colonOffset = MarkdownTextEditingSupport.utf16Length(String(linePrefix[..<colon.lowerBound]))
        let location = lineStart + colonOffset
        return CompletionContext(query: query, replacementRange: NSRange(location: location, length: cursor - location))
    }

    func fenceInfoContext(in text: String, linePrefix: String, lineStart: Int, cursor: Int) -> CompletionContext? {
        let leadingWhitespace = MarkdownTextEditingSupport.leadingWhitespaceLength(in: linePrefix)
        let contentStart = Self.index(afterLeadingWhitespace: leadingWhitespace, in: linePrefix)
        let content = linePrefix[contentStart...]
        guard let first = content.first, first == "`" || first == "~" else { return nil }
        let markerCount = content.prefix { $0 == first }.count
        guard markerCount >= 3 else { return nil }
        let query = String(content.dropFirst(markerCount))
        guard !query.contains(where: \.isWhitespace), !(first == "`" && query.contains("`")) else { return nil }
        guard MarkdownFenceScanner.openFence(in: text, before: lineStart, indentation: .anyWhitespace) == nil else {
            return nil
        }
        let location = lineStart + leadingWhitespace + markerCount
        return CompletionContext(query: query, replacementRange: NSRange(location: location, length: cursor - location))
    }

    func frontmatterKeyContext(
        text: String, line: MarkdownLine, linePrefix: String, cursor: Int
    ) -> CompletionContext? {
        guard isInsideFrontmatter(text: text, cursor: cursor) else { return nil }
        let leadingWhitespace = MarkdownTextEditingSupport.leadingWhitespaceLength(in: linePrefix)
        let contentStart = Self.index(afterLeadingWhitespace: leadingWhitespace, in: linePrefix)
        let query = String(linePrefix[contentStart...])
        guard !query.contains(":"), query.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else {
            return nil
        }
        let location = line.range.location + leadingWhitespace
        return CompletionContext(query: query, replacementRange: NSRange(location: location, length: cursor - location))
    }

    func isInsideFrontmatter(text: String, cursor: Int) -> Bool {
        guard let frontmatter = MarkdownFenceScanner.frontmatter(in: text), frontmatter.format == .yaml else {
            return false
        }
        let content = frontmatter.contentRange
        return cursor >= content.location && cursor < NSMaxRange(content)
    }

    func componentContext(
        linePrefix: String, lineStart: Int, cursor: Int, workspace: CompletionWorkspace
    ) -> CompletionContext? {
        guard workspace.currentFileKind == .mdx,
              let openAngle = linePrefix.range(of: "<", options: .backwards)
        else { return nil }
        let query = String(linePrefix[openAngle.upperBound...])
        guard !query.hasPrefix("/"),
              query.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." })
        else { return nil }
        let queryStart = MarkdownTextEditingSupport.utf16Length(String(linePrefix[..<openAngle.upperBound]))
        let location = lineStart + queryStart
        return CompletionContext(query: query, replacementRange: NSRange(location: location, length: cursor - location))
    }

    func lineStartContext(line: MarkdownLine, linePrefix: String, cursor: Int) -> CompletionContext? {
        let leadingWhitespace = MarkdownTextEditingSupport.leadingWhitespaceLength(in: linePrefix)
        let contentStart = Self.index(afterLeadingWhitespace: leadingWhitespace, in: linePrefix)
        let query = String(linePrefix[contentStart...])
        guard query.isEmpty || query.allSatisfy({ "#>-".contains($0) }) else { return nil }
        let location = line.range.location + leadingWhitespace
        return CompletionContext(query: query, replacementRange: NSRange(location: location, length: cursor - location))
    }

    func languageCompletions(context: CompletionContext, workspace: CompletionWorkspace) -> [Completion] {
        ranked(Self.languageIDs.enumerated().map {
            RankedCompletion(
                completion: Completion(label: $1, insertText: $1, kind: .language, replacementRange: context.replacementRange),
                matchText: $1, order: $0
            )
        }, query: context.query, workspace: workspace)
    }

    func linkCompletions(context: DestinationContext, workspace: CompletionWorkspace) -> [Completion] {
        var candidates: [RankedCompletion] = []
        let paths = workspace.markdownFilePaths.map { ($0, Completion.Kind.filePath) }
            + workspace.imageFilePaths.map { ($0, Completion.Kind.imagePath) }
        for (offset, (path, kind)) in paths.enumerated() {
            let display = context.prefixesDotSlash ? "./\(path)" : path
            candidates.append(RankedCompletion(
                completion: Completion(
                    id: "\(kind.rawValue):\(path)", label: display, insertText: display,
                    kind: kind, replacementRange: context.replacementRange
                ),
                matchText: path, order: offset
            ))
        }
        let base = candidates.count
        for (offset, anchor) in workspace.currentFileHeadingAnchors.enumerated() {
            candidates.append(RankedCompletion(
                completion: Completion(label: anchor, insertText: anchor, kind: .headingAnchor, replacementRange: context.replacementRange),
                matchText: anchor, order: base + offset
            ))
        }
        return ranked(candidates, query: context.matchQuery, workspace: workspace)
    }

    func imageCompletions(context: DestinationContext, workspace: CompletionWorkspace) -> [Completion] {
        ranked(workspace.imageFilePaths.enumerated().map { offset, path in
            let display = context.prefixesDotSlash ? "./\(path)" : path
            return RankedCompletion(
                completion: Completion(
                    id: "imagePath:\(path)", label: display, insertText: display,
                    kind: .imagePath, replacementRange: context.replacementRange
                ),
                matchText: path, order: offset
            )
        }, query: context.matchQuery, workspace: workspace)
    }

    func emojiCompletions(context: CompletionContext, workspace: CompletionWorkspace) -> [Completion] {
        ranked(Self.emojiShortcodes.enumerated().map {
            RankedCompletion(
                completion: Completion(
                    id: "emoji:\($1.name)", label: ":\($1.name):", insertText: $1.character,
                    kind: .emoji, replacementRange: context.replacementRange
                ),
                matchText: $1.name, order: $0
            )
        }, query: context.query, workspace: workspace)
    }

    func frontmatterCompletions(context: CompletionContext, workspace: CompletionWorkspace) -> [Completion] {
        let keys = unique(Self.builtInFrontmatterKeys + workspace.frontmatterKeys)
        return ranked(keys.enumerated().map {
            RankedCompletion(
                completion: Completion(label: $1, insertText: "\($1): ", kind: .frontmatterKey, replacementRange: context.replacementRange),
                matchText: $1, order: $0
            )
        }, query: context.query, workspace: workspace)
    }

    func componentCompletions(context: CompletionContext, text: String, workspace: CompletionWorkspace) -> [Completion] {
        let names = unique(workspace.componentNames + MDXImportParser.componentNames(in: text))
        return ranked(names.enumerated().map {
            RankedCompletion(
                completion: Completion(label: $1, insertText: $1, kind: .component, replacementRange: context.replacementRange),
                matchText: $1, order: $0
            )
        }, query: context.query, workspace: workspace)
    }

    func snippetCompletions(context: CompletionContext, workspace: CompletionWorkspace) -> [Completion] {
        let items = context.replacementRange.location > 0
            ? Self.snippets.filter { $0.label != "Frontmatter Block" } : Self.snippets
        let recentRanks = recentIDMap(workspace)
        let query = context.query
        return items.enumerated().map { order, snippet -> (completion: Completion, score: Int, order: Int) in
            let completion = Completion(
                label: snippet.label, insertText: snippet.insertText, detail: "Markdown snippet",
                kind: .snippet, replacementRange: context.replacementRange
            )
            let prefixBoost = !query.isEmpty && snippet.insertText.hasPrefix(query) ? 1000 : 0
            let recentBoost = recentRanks[completion.id].map { max(0, 250 - $0) } ?? 0
            return (completion, prefixBoost + recentBoost, order)
        }
        .sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
        .map(\.completion)
    }

    func ranked(_ candidates: [RankedCompletion], query: String, workspace: CompletionWorkspace) -> [Completion] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let recentRanks = recentIDMap(workspace)
        return candidates.compactMap { candidate -> (completion: Completion, score: Int, order: Int)? in
            let base: Int
            if q.isEmpty {
                base = 1000
            } else {
                let text = candidate.matchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if text.hasPrefix(q) { base = 2000 }
                else if fuzzyMatches(query: q, candidate: text) { base = 1000 }
                else { return nil }
            }
            let recent = recentRanks[candidate.completion.id].map { max(0, 250 - $0) } ?? 0
            return (candidate.completion, base + recent, candidate.order)
        }
        .sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.completion.label != rhs.completion.label {
                return lhs.completion.label.localizedStandardCompare(rhs.completion.label) == .orderedAscending
            }
            return lhs.order < rhs.order
        }
        .prefix(50)
        .map(\.completion)
    }

    func recentIDMap(_ workspace: CompletionWorkspace) -> [String: Int] {
        var ranks: [String: Int] = [:]
        for (rank, id) in workspace.recentlyUsedCompletionIDs.enumerated() where ranks[id] == nil { ranks[id] = rank }
        return ranks
    }

    func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }

    func fuzzyMatches(query: String, candidate: String) -> Bool {
        var idx = candidate.startIndex
        for ch in query {
            guard let found = candidate[idx...].firstIndex(of: ch) else { return false }
            idx = candidate.index(after: found)
        }
        return true
    }
}
