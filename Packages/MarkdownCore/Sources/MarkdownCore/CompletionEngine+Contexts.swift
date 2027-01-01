import Foundation

struct CompletionContext {
    enum Source {
        case destination(image: Bool, dotSlash: Bool)
        case emoji, language, frontmatter, component, snippet
    }

    let source: Source, query: String, replacementRange: NSRange

    static func content(of prefix: String) -> Substring {
        let indent = MarkdownTextEditingSupport.leadingWhitespaceLength(in: prefix)
        return prefix[prefix.utf16.index(prefix.startIndex, offsetBy: indent)...]
    }

    /// The text after an opening marker of three or more backticks or tildes. A backtick
    /// after a backtick marker makes the run inline code (CommonMark §4.5).
    static func fenceInfo(in content: Substring) -> Substring? {
        guard let marker = content.first, marker == "`" || marker == "~" else { return nil }
        let run = content.prefix { $0 == marker }, query = content[run.endIndex...]
        guard run.count >= 3, marker == "~" || !query.contains("`") else { return nil }
        return query.contains(where: \.isWhitespace) ? nil : query
    }

    /// Reads the current line first, so the common miss never scans the document.
    static func find(in text: String, prefix: String, cursor: Int, workspace: CompletionWorkspace) -> Self? {
        let content = content(of: prefix), lineStart = cursor - prefix.utf16.count
        let fence = fenceInfo(in: CodeFenceEditing.prefixAfterDocumentBOM(prefix, endingAt: cursor)
            .map { Self.content(of: $0) } ?? content)
        let isKey = content.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        let block = inline(prefix, cursor: cursor, isMDX: workspace.currentFileKind == .mdx)
            ?? (content.allSatisfy { "#>-".contains($0) } ? Self(.snippet, replacing: content, before: cursor) : nil)
        guard fence != nil || isKey || block != nil else { return nil }

        // YAML frontmatter offers keys only, and fenced code offers nothing.
        if let yaml = MarkdownFenceScanner.frontmatter(in: text), yaml.format == .yaml,
           NSLocationInRange(cursor, yaml.contentRange)
        { return isKey ? Self(.frontmatter, replacing: content, before: cursor) : nil }
        if let fence, MarkdownFenceScanner.canStartFence(in: text, lineStart: lineStart, indentation: .anyWhitespace) {
            return Self(.language, replacing: fence, before: cursor)
        }
        // A marker left of the cursor puts it in the info string; one to its right does not count yet.
        let startsFence = content.hasPrefix("```") || content.hasPrefix("~~~")
        return MarkdownFenceScanner.isInsideFence(in: text, before: startsFence ? cursor : lineStart) ? nil : block
    }

    init(source: Source, query: String, replacementRange: NSRange) {
        self.source = source
        self.query = query
        self.replacementRange = replacementRange
    }

    private init(_ source: Source, replacing suffix: Substring, before cursor: Int, skipping count: Int = 0) {
        let length = suffix.utf16.count
        self.init(source: source, query: String(suffix.dropFirst(count)),
                  replacementRange: NSRange(cursor - length, length))
    }

    private static func inline(_ prefix: String, cursor: Int, isMDX: Bool) -> Self? {
        if let destination = prefix.range(of: "](", options: .backwards) {
            let query = prefix[destination.upperBound...]
            if !query.contains(where: { $0.isWhitespace || $0 == ")" }) {
                let dotSlash = query.hasPrefix("./"), image = isImage(label: prefix[..<destination.lowerBound])
                return Self(.destination(image: image, dotSlash: dotSlash), replacing: query, before: cursor,
                            skipping: dotSlash ? 2 : 0)
            }
        }
        // Two characters after the colon, and none straight after an ASCII letter or digit, so URLs,
        // times, `key:` and a finished `:smile:` stay quiet while `cell|:sm` and `你好:sm` offer emoji.
        if let colon = prefix.lastIndex(of: ":"), !endsWithASCIIWordCharacter(prefix[..<colon]) {
            let query = prefix[colon...].dropFirst()
            if query.count >= 2, query.allSatisfy({ $0.isLetter || $0.isNumber || "_-+".contains($0) }) {
                return Self(.emoji, replacing: prefix[colon...], before: cursor, skipping: 1)
            }
        }
        if isMDX, let angle = prefix.lastIndex(of: "<") {
            let query = prefix[angle...].dropFirst()
            if query.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }) {
                return Self(.component, replacing: query, before: cursor)
            }
        }
        return nil
    }

    private static func endsWithASCIIWordCharacter(_ text: Substring) -> Bool {
        text.last.map { $0.isASCII && ($0.isLetter || $0.isNumber) } ?? false
    }

    /// Whether the `[` matching the label's end follows a `!`, past nested brackets in the alt text.
    private static func isImage(label: Substring) -> Bool {
        var depth = 1
        for index in label.indices.reversed() {
            if label[index] == "]" { depth += 1 } else if label[index] == "[" { depth -= 1 }
            if depth == 0 { return label[..<index].last == "!" }
        }
        return false
    }
}
