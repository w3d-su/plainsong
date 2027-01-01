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

    public let id: String, label: String, insertText: String, detail: String?, kind: Kind, replacementRange: NSRange

    public init(
        id: String? = nil, label: String, insertText: String,
        detail: String? = nil, kind: Kind, replacementRange: NSRange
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
    static let languageIDs = [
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
    private static let lineEndings = CharacterSet(charactersIn: "\r\n")

    public init() {}

    /// Tests the current line up to the caret, before inserting `typed`. The caller must omit one
    /// leading U+FEFF only at document offset zero; this check treats any remaining one as content.
    public static func typingExtendsFenceInfo(linePrefix: @autoclosure () -> String?, typed: String) -> Bool {
        guard typed.utf16.count == 1, typed != "`", typed != "~", !typed.contains(where: \.isWhitespace),
              let prefix = linePrefix() else { return false }
        return CompletionContext.fenceInfo(in: CompletionContext.content(of: prefix)) != nil
    }

    public func complete(text: String, cursor: Int, workspace: CompletionWorkspace) -> [Completion] {
        guard !Task.isCancelled else { return [] }
        let storage = text as NSString, cursor = min(max(cursor, 0), storage.length)
        let terminator = storage.rangeOfCharacter(
            from: Self.lineEndings,
            options: .backwards,
            range: NSRange(0, cursor)
        )
        let start = terminator.location == NSNotFound ? 0 : NSMaxRange(terminator)
        if start == cursor, cursor > 0, cursor < storage.length,
           storage.character(at: cursor - 1) == 13, storage.character(at: cursor) == 10 { return [] }
        let prefix = storage.slice(start, cursor - start)
        return CompletionContext.find(in: text, prefix: prefix, cursor: cursor, workspace: workspace)
            .map { completions(for: $0, in: text, workspace: workspace) } ?? []
    }

    private func completions(
        for context: CompletionContext, in text: String, workspace: CompletionWorkspace
    ) -> [Completion] {
        let range = context.replacementRange
        var ranking = CompletionRanking(context: context, recentIDs: workspace.recentlyUsedCompletionIDs)
        switch context.source {
        case let .destination(image, dotSlash):
            if !image { ranking.add(workspace.markdownFilePaths, kind: .filePath, dotSlash: dotSlash) }
            ranking.add(workspace.imageFilePaths, kind: .imagePath, dotSlash: dotSlash)
            if !image { ranking.add(workspace.currentFileHeadingAnchors, kind: .headingAnchor) }
        case .language:
            ranking.add(Self.languageIDs, kind: .language)
            return ranking.languages(keeping: context.query)
        case .component:
            ranking.add(unique(workspace.componentNames + MDXImportParser.componentNames(in: text)), kind: .component)
        case .frontmatter:
            ranking.add(unique(Self.builtInFrontmatterKeys + workspace.frontmatterKeys), kind: .frontmatterKey)
        case .emoji:
            for (name, character) in Self.emojiShortcodes {
                ranking.offer(name) {
                    Completion(id: "emoji:\(name)", label: ":\(name):", insertText: character, kind: .emoji,
                               replacementRange: $0)
                }
            }
        case .snippet:
            return ranking.keepingAll(Self.snippets.compactMap { label, insertion in
                range.location > 0 && label == "Frontmatter Block" ? nil : Completion(
                    label: label, insertText: insertion, detail: "Markdown snippet", kind: .snippet,
                    replacementRange: range
                )
            }, preferringPrefix: context.query)
        }
        return ranking.results
    }

    private func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }
}
