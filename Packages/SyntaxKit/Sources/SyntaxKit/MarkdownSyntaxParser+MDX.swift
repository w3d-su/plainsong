import Foundation
import MarkdownCore
import SwiftTreeSitter

extension MarkdownSyntaxParser {
    static let tsxHighlightQuerySource = """
    ["as" "async" "await" "break" "case" "catch" "class" "const" "continue" "debugger"
     "default" "delete" "do" "else" "export" "extends" "finally" "for" "from" "function"
     "if" "import" "in" "instanceof" "let" "new" "of" "return" "switch" "throw" "try"
     "typeof" "var" "void" "while" "with" "yield" "abstract" "declare" "enum" "implements"
     "interface" "keyof" "namespace" "private" "protected" "public" "readonly" "override"
     "satisfies" "type"] @keyword
    (string) @string (template_string) @string
    (jsx_opening_element name: [(identifier) (jsx_namespace_name)] @tag)
    (jsx_closing_element name: [(identifier) (jsx_namespace_name)] @tag)
    (jsx_self_closing_element name: [(identifier) (jsx_namespace_name)] @tag)
    (jsx_attribute (property_identifier) @attribute)
    ["<" ">" "</" "/>" "{" "}" "="] @punctuation
    """

    private static let tsxCaptureKinds: [String: MarkdownSyntaxToken.Kind] = [
        "keyword": .tsxKeyword, "string": .tsxString, "string.special": .tsxString,
        "tag": .tsxTag, "attribute": .tsxAttribute, "punctuation": .tsxPunctuation,
    ]

    func appendMDXTokens(
        in nsSource: NSString, htmlBlocks: [NSRange], inlineHTMLs: [NSRange],
        canParseTSX: Bool, from firstVisible: Int, to tokens: inout [MarkdownSyntaxToken]
    ) {
        let excluded = MDXRangeSet(tokens.compactMap {
            $0.kind == .codeBlock || $0.kind == .frontmatter ? $0.range : nil
        })
        var lineRanges: [NSRange] = [], loc = firstVisible
        while loc < nsSource.length {
            let lineRange = nsSource.markdownLineRange(containing: loc)
            let rawLine = nsSource.substring(with: lineRange)
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if isMDXESMLine(trimmed) || isMDXJSXLine(trimmed), !excluded.intersects(lineRange) {
                if canParseTSX {
                    appendTSXTokens(
                        in: rawLine,
                        baseLocation: lineRange.location,
                        fallbackRange: lineRange,
                        to: &tokens
                    )
                    lineRanges.append(lineRange)
                } else { tokens.append(.init(kind: .mdxSource, range: lineRange)) }
            }
            loc = NSMaxRange(lineRange)
        }
        guard canParseTSX else { return }
        let lineSet = MDXRangeSet(lineRanges)
        for rng in htmlBlocks + inlineHTMLs.filter({ !lineSet.intersects($0) })
            where NSMaxRange(rng) <= nsSource.length
        {
            appendTSXTokens(
                in: nsSource.substring(with: rng),
                baseLocation: rng.location,
                fallbackRange: rng,
                to: &tokens
            )
        }
    }

    func appendTSXTokens(
        in source: String, baseLocation: Int, fallbackRange: NSRange, to tokens: inout [MarkdownSyntaxToken]
    ) {
        guard !source.isEmpty, let res = tsxResources(), let tree = res.parser.parse(source),
              let root = tree.rootNode
        else {
            tokens.append(.init(kind: .mdxSource, range: fallbackRange))
            return
        }
        for hit in res.query.execute(node: root, in: tree).highlights() {
            if let kind = Self.tsxCaptureKinds[hit.name] {
                tokens.append(.init(kind: kind, range: hit.range.offset(by: baseLocation)))
            }
        }
    }

    func isMDXESMLine(_ line: String) -> Bool {
        line.hasPrefix("import ") || line.hasPrefix("export ")
    }

    /// MDX reads a top-level block whose first line starts with `import ` or `export ` at
    /// column 0 as JavaScript up to the next blank line. Markdown parses it as a paragraph,
    /// so its `*`, `_` and backticks would fold as inline markup.
    func isMDXESMBlock(_ paragraph: Node, storage: NSString) -> Bool {
        guard let parentType = paragraph.parent?.nodeType, parentType == "document" || parentType == "section" else {
            return false
        }
        let loc = nsRange(for: paragraph).location
        guard loc + 7 <= storage.length,
              loc == 0 || storage.character(at: loc - 1) == 10 || storage.character(at: loc - 1) == 13
        else { return false }
        return isMDXESMLine(storage.substring(with: NSRange(loc, 7)))
    }

    /// Recognizes JSX open/close/fragment tags while rejecting CommonMark URI/email autolinks.
    func isMDXJSXLine(_ line: String) -> Bool {
        guard line.hasPrefix("<") else { return false }
        let afterOpen = line.dropFirst()
        if afterOpen.hasPrefix(">") || afterOpen.hasPrefix("/>") { return true }
        let isClosing = afterOpen.hasPrefix("/")
        guard let first = (isClosing ? afterOpen.dropFirst() : afterOpen).first,
              first.isLetter || first == "_" || first == "$" else { return false }
        return isClosing || !Self.looksLikeAutolink(afterOpen)
    }

    private static func looksLikeAutolink(_ afterOpen: Substring) -> Bool {
        guard let close = afterOpen.firstIndex(of: ">") else { return false }
        let inner = afterOpen[..<close]
        guard !inner.contains(where: \.isWhitespace) else { return false }
        if let colon = inner.firstIndex(of: ":") {
            let scheme = inner[..<colon], afterColon = inner[inner.index(after: colon)...]
            let validScheme = (2 ... 32)
                .contains(scheme.count) && (scheme.first.map { $0.isASCII && $0.isLetter } ?? false)
                && scheme.dropFirst().allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0)) }
            if validScheme, afterColon.hasPrefix("//") || afterColon.contains("@") || scheme.lowercased() == "mailto" {
                return true
            }
        }
        return inner.contains("@") && !inner.contains("=")
    }
}

/// Disjoint sorted ranges supporting O(log N) intersection checks.
struct MDXRangeSet {
    private let ranges: [NSRange]
    init(_ ranges: [NSRange]) {
        self.ranges = NSRange.merged(ranges)
    }

    func intersects(_ range: NSRange) -> Bool {
        guard range.length > 0 else { return false }
        var low = 0, high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(ranges[mid]) <= range.location { low = mid + 1 } else { high = mid }
        }
        return low < ranges.count && ranges[low].location < NSMaxRange(range)
    }
}

/// Document text prepared for a full or visible-range block parse.
struct MarkdownParseFragment {
    let text: String, frontmatterRangeAtEOF: NSRange?, base: Int

    /// A blank line prevents tree-sitter-markdown from treating a mid-document fence or
    /// an indented fence at the start of the document as metadata.
    init?(source: String, range: NSRange) {
        let nsSource = source as NSString
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0,
              NSMaxRange(range) <= nsSource.length else { return nil }
        // O(1) pure-ASCII direct UTF-8 slice avoids walking 1 MiB UTF-16 offsets from 0.
        let body = source.utf8.count == nsSource.length
            ? String(source[source.utf8.index(source.startIndex, offsetBy: range.location) ..<
                    source.utf8.index(source.startIndex, offsetBy: NSMaxRange(range))])
            : nsSource.substring(with: range)
        self.init(body, location: range.location, reachesEOF: NSMaxRange(range) == nsSource.length)
    }

    /// Tree-sitter skips a leading U+FEFF, so a retained one stays in the parser input
    /// unless the blank line replaces it; either way the offsets still line up.
    init(_ body: String, location: Int = 0, reachesEOF: Bool = true) {
        let hasBOM = location == 0 && body.hasPrefix("\u{FEFF}"), content = hasBOM ? body.dropFirst() : body[...]
        if location > 0 || Self.hasIndentedFrontmatterMarker(content) {
            text = "\n" + content
            base = hasBOM ? 0 : location - 1
            frontmatterRangeAtEOF = nil
        } else if reachesEOF, Self.hasMatchingFenceAtEOF(content),
                  let range = MarkdownFenceScanner.frontmatterRange(in: body), range.length == body.utf16.count
        {
            let start = hasBOM ? 1 : 0
            text = body + "\n"
            base = 0
            frontmatterRangeAtEOF = NSRange(start, range.length - start)
        } else {
            text = body
            base = location
            frontmatterRangeAtEOF = nil
        }
    }

    private static func hasIndentedFrontmatterMarker(_ source: Substring) -> Bool {
        guard source.utf8.first == 0x20 || source.utf8.first == 0x09 else { return false }
        let marker = source.utf8.drop { $0 == 0x20 || $0 == 0x09 }
        return marker.starts(with: "---".utf8) || marker.starts(with: "+++".utf8)
    }

    private static func hasMatchingFenceAtEOF(_ source: Substring) -> Bool {
        guard source.hasPrefix("---") || source.hasPrefix("+++") else { return false }
        let tail = source.utf8.reversed().drop { $0 == 0x20 || $0 == 0x09 }
        guard tail.starts(with: source.utf8.prefix(3)) else { return false }
        let prev = tail.dropFirst(3).first
        return prev == 0x0A || prev == 0x0D
    }

    /// Non-empty parser tokens at document offsets, ordered by start and, at a shared
    /// start, longest first, cut at the fragment offset `firstVisible`.
    func documentTokens(_ tokens: [MarkdownSyntaxToken], from firstVisible: Int) -> [MarkdownSyntaxToken] {
        let visible = firstVisible == 0 ? tokens : tokens.map {
            let start = max($0.range.location, firstVisible)
            return .init(kind: $0.kind, range: NSRange(start, max(0, NSMaxRange($0.range) - start)))
        }
        let sorted = visible.filter { $0.range.location != NSNotFound && $0.range.length > 0 }.sorted {
            $0.range.location != $1.range.location
                ? $0.range.location < $1.range.location : $0.range.length > $1.range.length
        }
        return base == 0 ? sorted : sorted.map { .init(kind: $0.kind, range: $0.range.offset(by: base)) }
    }
}

extension NSRange {
    init(_ loc: Int, _ len: Int) {
        self.init(location: loc, length: len)
    }

    static func merged(_ ranges: [NSRange]) -> [NSRange] {
        var out: [NSRange] = []
        for range in ranges.filter({ $0.location != NSNotFound && $0.length > 0 })
            .sorted(by: { $0.location != $1.location ? $0.location < $1.location : $0.length < $1.length })
        {
            if let last = out.last, range.location <= NSMaxRange(last) {
                out[out.count - 1] = NSRange(last.location, max(NSMaxRange(last), NSMaxRange(range)) - last.location)
            } else { out.append(range) }
        }
        return out
    }

    func clamped(toLength length: Int) -> NSRange {
        guard location != NSNotFound else { return NSRange(0, 0) }
        let loc = min(max(location, 0), length), (sum, ovf) = location.addingReportingOverflow(self.length)
        return NSRange(loc, min(max(ovf ? (self.length > 0 ? Int.max : Int.min) : sum, loc), length) - loc)
    }

    func offset(by delta: Int) -> NSRange {
        NSRange(location + delta, length)
    }

    func intersects(_ other: NSRange) -> Bool {
        NSIntersectionRange(self, other).length > 0
    }
}

struct LineBounds { let start: Int, contentsEnd: Int, end: Int }

extension NSString {
    func markdownLineBounds(containing index: Int) -> LineBounds {
        guard length > 0 else { return LineBounds(start: 0, contentsEnd: 0, end: 0) }
        var start = min(max(index, 0), length)
        if start > 0, start < length, character(at: start) == 10, character(at: start - 1) == 13 { start -= 1 }
        while start > 0, character(at: start - 1) != 10, character(at: start - 1) != 13 {
            start -= 1
        }
        var contentsEnd = start
        while contentsEnd < length, character(at: contentsEnd) != 10,
              character(at: contentsEnd) != 13
        {
            contentsEnd += 1
        }
        var end = contentsEnd
        if end < length {
            let unit = character(at: end)
            end += 1
            if unit == 13, end < length, character(at: end) == 10 { end += 1 }
        }
        return LineBounds(start: start, contentsEnd: contentsEnd, end: end)
    }

    /// The line containing `index`, with its terminator. Only LF, CR and CRLF end a
    /// Markdown line; `lineRange(for:)` also splits at U+2028, U+2029 and U+0085, which
    /// CommonMark keeps inside the line.
    func markdownLineRange(containing index: Int) -> NSRange {
        let bounds = markdownLineBounds(containing: index)
        return NSRange(bounds.start, bounds.end - bounds.start)
    }
}
