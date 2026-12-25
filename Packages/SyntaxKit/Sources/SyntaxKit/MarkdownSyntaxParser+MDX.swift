import Foundation
import MarkdownCore
import SwiftTreeSitter

extension MarkdownSyntaxParser {
    static let tsxHighlightQuerySource = """
    [
      "as" "async" "await" "break" "case" "catch" "class" "const" "continue" "debugger"
      "default" "delete" "do" "else" "export" "extends" "finally" "for" "from" "function"
      "if" "import" "in" "instanceof" "let" "new" "of" "return" "switch" "throw" "try"
      "typeof" "var" "void" "while" "with" "yield" "abstract" "declare" "enum" "implements"
      "interface" "keyof" "namespace" "private" "protected" "public" "readonly" "override"
      "satisfies" "type"
    ] @keyword
    (string) @string
    (template_string) @string
    (jsx_opening_element name: [(identifier) (jsx_namespace_name)] @tag)
    (jsx_closing_element name: [(identifier) (jsx_namespace_name)] @tag)
    (jsx_self_closing_element name: [(identifier) (jsx_namespace_name)] @tag)
    (jsx_attribute (property_identifier) @attribute)
    ["<" ">" "</" "/>" "{" "}" "="] @punctuation
    """

    func appendMDXTokens(
        in nsSource: NSString,
        htmlBlocks: [NSRange],
        inlineHTMLs: [NSRange],
        canParseTSX: Bool,
        to tokens: inout [MarkdownSyntaxToken]
    ) {
        let excluded = MDXRangeSet(tokens.compactMap {
            ($0.kind == .codeBlock || $0.kind == .frontmatter) ? $0.range : nil
        })
        guard canParseTSX else {
            var location = 0
            while location < nsSource.length {
                let lineRange = nsSource.markdownLineRange(containing: location)
                let trimmed = nsSource.substring(with: lineRange).trimmingCharacters(in: .whitespacesAndNewlines)
                if isMDXESMLine(trimmed) || isMDXJSXLine(trimmed), !excluded.intersects(lineRange) {
                    tokens.append(MarkdownSyntaxToken(kind: .mdxSource, range: lineRange))
                }
                location = NSMaxRange(lineRange)
            }
            return
        }

        var lineRanges: [NSRange] = []
        var location = 0
        while location < nsSource.length {
            let lineRange = nsSource.markdownLineRange(containing: location)
            let rawLine = nsSource.substring(with: lineRange)
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if isMDXESMLine(trimmed) || isMDXJSXLine(trimmed), !excluded.intersects(lineRange) {
                appendTSXTokens(in: rawLine, baseLocation: lineRange.location, fallbackRange: lineRange, to: &tokens)
                lineRanges.append(lineRange)
            }
            location = NSMaxRange(lineRange)
        }
        let lineRangeSet = MDXRangeSet(lineRanges)
        for range in htmlBlocks where NSMaxRange(range) <= nsSource.length {
            appendTSXTokens(
                in: nsSource.substring(with: range),
                baseLocation: range.location,
                fallbackRange: range,
                to: &tokens
            )
        }
        for range in inlineHTMLs where !lineRangeSet.intersects(range) && NSMaxRange(range) <= nsSource.length {
            appendTSXTokens(
                in: nsSource.substring(with: range),
                baseLocation: range.location,
                fallbackRange: range,
                to: &tokens
            )
        }
    }

    func appendTSXTokens(
        in source: String,
        baseLocation: Int,
        fallbackRange: NSRange,
        to tokens: inout [MarkdownSyntaxToken]
    ) {
        guard !source.isEmpty, let resources = tsxResources(),
              let tree = resources.parser.parse(source), let root = tree.rootNode
        else {
            tokens.append(MarkdownSyntaxToken(kind: .mdxSource, range: fallbackRange))
            return
        }
        for highlight in resources.query.execute(node: root, in: tree).highlights() {
            guard let kind = MarkdownSyntaxToken.Kind(tsxCaptureName: highlight.name) else { continue }
            tokens.append(MarkdownSyntaxToken(
                kind: kind, range: NSRange(
                    location: baseLocation + highlight.range.location,
                    length: highlight.range.length
                )
            ))
        }
    }

    func isMDXESMLine(_ line: String) -> Bool {
        for kw in ["import", "export"] where line.hasPrefix(kw) {
            let after = line.dropFirst(kw.count).first
            if after == " " || after == "\t" || after == "{" || after == "*" { return true }
        }
        return false
    }

    func isMDXESMBlock(_ paragraph: Node, storage: NSString) -> Bool {
        guard let parentType = paragraph.parent?.nodeType, parentType == "document" || parentType == "section" else {
            return false
        }
        let loc = nsRange(for: paragraph).location
        guard loc + 7 <= storage.length else { return false }
        if loc > 0 {
            let prev = storage.character(at: loc - 1)
            guard prev == 10 || prev == 13 else { return false }
        }
        return isMDXESMLine(storage.substring(with: NSRange(location: loc, length: 7)))
    }

    /// Recognizes JSX open/close/fragment tags (`<Card`, `</Card>`, `<>`, `</>`, `<_Card`, `<$Box`)
    /// while rejecting CommonMark URI/email autolinks (`<https://...>`, `<mailto:...>`, `<user@host>`).
    func isMDXJSXLine(_ line: String) -> Bool {
        guard line.hasPrefix("<") else { return false }
        let afterOpen = line.dropFirst()
        if afterOpen.hasPrefix(">") || afterOpen.hasPrefix("/>") { return true }
        let isClosing = afterOpen.hasPrefix("/")
        let rest = isClosing ? afterOpen.dropFirst() : afterOpen
        guard let first = rest.first, first.isLetter || first == "_" || first == "$" else { return false }
        if !isClosing, Self.looksLikeAutolink(afterOpen) { return false }
        return true
    }

    private static func looksLikeAutolink(_ afterOpen: Substring) -> Bool {
        guard let close = afterOpen.firstIndex(of: ">") else { return false }
        let inner = afterOpen[..<close]
        guard !inner.contains(where: \.isWhitespace) else { return false }
        if let colon = inner.firstIndex(of: ":") {
            let scheme = inner[..<colon]
            if (2 ... 32).contains(scheme.count), let first = scheme.first, first.isASCII, first.isLetter,
               scheme.dropFirst().allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0)) })
            {
                let afterColon = inner[inner.index(after: colon)...]
                if afterColon.hasPrefix("//") || afterColon.contains("@") || scheme.lowercased() == "mailto" {
                    return true
                }
            }
        }
        return inner.contains("@") && !inner.contains("=")
    }
}

private extension MarkdownSyntaxToken.Kind {
    init?(tsxCaptureName: String) {
        switch tsxCaptureName {
        case "keyword": self = .tsxKeyword
        case "string", "string.special": self = .tsxString
        case "tag": self = .tsxTag
        case "attribute": self = .tsxAttribute
        case "punctuation": self = .tsxPunctuation
        default: return nil
        }
    }
}

/// Disjoint sorted ranges supporting O(log N) intersection checks.
struct MDXRangeSet {
    private let ranges: [NSRange]

    init(_ ranges: [NSRange]) {
        var merged: [NSRange] = []
        for range in ranges.sorted(by: { $0.location < $1.location }) where range.length > 0 {
            if let last = merged.last, range.location <= NSMaxRange(last) {
                merged[merged.count - 1] = NSRange(
                    location: last.location,
                    length: max(NSMaxRange(last), NSMaxRange(range)) - last.location
                )
            } else {
                merged.append(range)
            }
        }
        self.ranges = merged
    }

    func intersects(_ range: NSRange) -> Bool {
        guard range.length > 0 else { return false }
        var low = 0; var high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(ranges[mid]) <= range.location { low = mid + 1 } else { high = mid }
        }
        return low < ranges.count && ranges[low].location < NSMaxRange(range)
    }
}

/// Document text prepared for a full or visible-range block parse.
struct MarkdownParseFragment {
    let text: String
    let frontmatterRangeAtEOF: NSRange?
    let base: Int

    init?(source: String, range: NSRange) {
        let nsSource = source as NSString
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0,
              NSMaxRange(range) <= nsSource.length else { return nil }
        let body: String
        // O(1) pure-ASCII direct UTF-8 slice avoids walking 1 MiB UTF-16 offsets from 0.
        if source.utf8.count == nsSource.length {
            let start = source.utf8.index(source.startIndex, offsetBy: range.location)
            let end = source.utf8.index(start, offsetBy: range.length)
            body = String(source[start ..< end])
        } else {
            body = nsSource.substring(with: range)
        }
        self.init(body, location: range.location, reachesEOF: NSMaxRange(range) == nsSource.length)
    }

    init(_ body: String, location: Int = 0, reachesEOF: Bool = true) {
        let hasBOM = location == 0 && body.hasPrefix("\u{FEFF}")
        let content = hasBOM ? body.dropFirst() : body[...]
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
            frontmatterRangeAtEOF = NSRange(location: start, length: range.length - start)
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

    func documentTokens(_ tokens: [MarkdownSyntaxToken]) -> [MarkdownSyntaxToken] {
        let sorted = tokens
            .filter { $0.range.location != NSNotFound && $0.range.length > 0 }
            .sorted {
                $0.range.location != $1.range.location ? $0.range.location < $1.range.location : $0.range.length > $1
                    .range.length
            }
        guard base != 0 else { return sorted }
        return sorted.map { MarkdownSyntaxToken(kind: $0.kind, range: $0.range.offset(by: base)) }
    }
}

extension NSRange {
    func clamped(toLength length: Int) -> NSRange {
        guard location != NSNotFound else { return NSRange(location: 0, length: 0) }
        let loc = min(max(location, 0), length)
        let (sum, overflow) = location.addingReportingOverflow(self.length)
        let end = min(max(overflow ? (self.length > 0 ? Int.max : Int.min) : sum, loc), length)
        return NSRange(location: loc, length: end - loc)
    }

    func offset(by delta: Int) -> NSRange {
        NSRange(location: location + delta, length: length)
    }

    func intersects(_ other: NSRange) -> Bool {
        NSIntersectionRange(self, other).length > 0
    }
}

extension NSString {
    func markdownLineRange(containing index: Int) -> NSRange {
        guard length > 0 else { return NSRange(location: 0, length: 0) }
        var start = min(max(index, 0), length)
        if start > 0, start < length, character(at: start) == 10, character(at: start - 1) == 13 { start -= 1 }
        while start > 0 {
            let prev = character(at: start - 1)
            if prev == 10 || prev == 13 { break }
            start -= 1
        }
        var end = start
        while end < length {
            let unit = character(at: end)
            end += 1
            if unit == 10 { break }
            if unit == 13 { if end < length, character(at: end) == 10 { end += 1 }; break }
        }
        return NSRange(location: start, length: end - start)
    }
}
