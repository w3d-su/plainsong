import Foundation

struct CompletionContext {
    enum Source {
        case destination(image: Bool, dotSlash: Bool)
        case emoji, language, frontmatter, component, snippet
    }

    let source: Source
    let query: String
    let replacementRange: NSRange

    static func content(of prefix: String) -> Substring {
        let indent = MarkdownTextEditingSupport.leadingWhitespaceLength(in: prefix)
        return prefix[prefix.utf16.index(prefix.startIndex, offsetBy: indent)...]
    }

    /// The text after an opening marker of three or more backticks or tildes. A backtick
    /// after a backtick marker makes the run inline code (CommonMark §4.5).
    static func fenceInfo(in content: Substring) -> Substring? {
        guard let marker = content.first, marker == "`" || marker == "~" else { return nil }
        let run = content.prefix { $0 == marker }
        let query = content[run.endIndex...]
        guard run.count >= 3, marker == "~" || !query.contains("`") else { return nil }
        return query.contains(where: \.isWhitespace) ? nil : query
    }

    static func find(in text: String, prefix: String, cursor: Int, workspace: CompletionWorkspace) -> Self? {
        func context(_ source: Source, replacing suffix: Substring, skipping count: Int = 0) -> Self {
            let length = suffix.utf16.count
            return Self(source: source, query: String(suffix.dropFirst(count)),
                        replacementRange: NSRange(location: cursor - length, length: length))
        }

        if let destination = prefix.range(of: "](", options: .backwards) {
            let query = prefix[destination.upperBound...]
            let label = prefix[..<destination.lowerBound]
            if !query.contains(where: { $0.isWhitespace || $0 == ")" }) {
                let image = label.lastIndex(of: "[").map { label[..<$0].last == "!" } ?? false
                let dotSlash = query.hasPrefix("./")
                let source = Source.destination(image: image, dotSlash: dotSlash)
                return context(source, replacing: query, skipping: dotSlash ? 2 : 0)
            }
        }
        if let colon = prefix.lastIndex(of: ":"),
           prefix[colon...].dropFirst().allSatisfy({ $0.isLetter || $0.isNumber || "_-+".contains($0) })
        {
            return context(.emoji, replacing: prefix[colon...], skipping: 1)
        }

        let content = content(of: prefix)
        let fenceContent = CodeFenceEditing.prefixAfterDocumentBOM(prefix, endingAt: cursor)
            .map { Self.content(of: $0) } ?? content
        if let query = fenceInfo(in: fenceContent),
           MarkdownFenceScanner.canStartFence(
               in: text, lineStart: cursor - prefix.utf16.count, indentation: .anyWhitespace
           )
        {
            return context(.language, replacing: query)
        }
        if content.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }),
           let block = MarkdownFenceScanner.frontmatter(in: text), block.format == .yaml,
           NSLocationInRange(cursor, block.contentRange)
        {
            return context(.frontmatter, replacing: content)
        }
        if let angle = prefix.lastIndex(of: "<"), workspace.currentFileKind == .mdx {
            let query = prefix[angle...].dropFirst()
            if query.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }),
               MarkdownFenceScanner.openFence(in: text, before: cursor) == nil
            {
                return context(.component, replacing: query)
            }
        }
        guard content.allSatisfy({ "#>-".contains($0) }) else { return nil }
        return context(.snippet, replacing: content)
    }
}
