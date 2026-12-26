import Foundation

extension CompletionEngine {
    static let languageIDs = [
        "swift", "ts", "tsx", "js", "jsx", "python", "mermaid", "bash", "zsh", "json",
        "yaml", "html", "css", "go", "rust", "sql", "diff", "text",
    ]

    static let emojiShortcodes: [(name: String, character: String)] = [
        ("smile", "😄"),
        ("smiley", "😃"),
        ("sparkles", "✨"),
        ("heart", "❤️"),
        ("thumbsup", "👍"),
        ("warning", "⚠️"),
        ("rocket", "🚀"),
        ("white_check_mark", "✅"),
    ]

    static let builtInFrontmatterKeys = [
        "title", "description", "date", "tags", "draft", "slug",
    ]

    static let snippets: [(label: String, insertText: String)] = [
        ("Heading 1", "# "),
        ("Heading 2", "## "),
        ("Heading 3", "### "),
        ("Block Quote", "> "),
        ("Bullet List", "- "),
        ("Task Item", "- [ ] "),
        ("Table", "| Column | Column |\n| --- | --- |\n|  |  |"),
        ("Fenced Code Block", "```\n\n```"),
        ("Frontmatter Block", "---\ntitle: \ndescription: \ndate: \ntags: []\ndraft: false\nslug: \n---\n\n"),
    ]

    func completions(for context: CompletionContext, in text: String, workspace: CompletionWorkspace) -> [Completion] {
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
                ranking.offer(name) { range in
                    Completion(id: "emoji:\(name)", label: ":\(name):", insertText: character,
                               kind: .emoji, replacementRange: range)
                }
            }
        case .snippet:
            return Self.snippets.compactMap { label, insertion in
                guard range.location == 0 || label != "Frontmatter Block" else { return nil }
                return Completion(label: label, insertText: insertion, detail: "Markdown snippet",
                                  kind: .snippet, replacementRange: range)
            }
        }
        return ranking.results
    }

    private func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}
