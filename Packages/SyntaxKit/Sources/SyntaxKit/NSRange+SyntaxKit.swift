import Foundation
import MarkdownCore

extension NSRange {
    func clamped(toLength length: Int) -> NSRange {
        guard location != NSNotFound else { return NSRange(location: 0, length: 0) }
        let clampedLocation = min(max(location, 0), length)
        // An unvalidated caller range can have `location + length` past `Int.max`.
        let (sum, overflow) = location.addingReportingOverflow(self.length)
        let end = overflow ? (self.length > 0 ? Int.max : Int.min) : sum
        let clampedEnd = min(max(end, clampedLocation), length)
        return NSRange(location: clampedLocation, length: clampedEnd - clampedLocation)
    }
}

/// Document text prepared for a full or visible-range block parse.
struct MarkdownParseFragment {
    let text: String
    let frontmatterRangeAtEOF: NSRange?
    /// Added to a parser offset to get the document offset, accounting for any prefixed newline.
    let base: Int

    /// A blank line prevents tree-sitter-markdown from treating a mid-document fence or
    /// an indented fence at the start of the document as metadata.
    init?(source: String, range: NSRange) {
        guard let stringRange = Range(range, in: source) else {
            return nil
        }
        let slice = source[stringRange]
        // A bound inside a surrogate pair is rounded to the whole character, which would
        // shift every offset. Decoding the exact units keeps one unit per split half.
        let body = slice.utf16.count == range.length
            ? String(slice)
            : String(decoding: source.utf16[stringRange], as: UTF16.self)
        self.init(body, location: range.location, reachesEOF: stringRange.upperBound == source.endIndex)
    }

    /// Tree-sitter skips a leading U+FEFF, so a retained one stays in the parser input
    /// unless the blank line replaces it; either way the offsets still line up.
    init(_ body: String, location: Int = 0, reachesEOF: Bool = true) {
        let hasLeadingBOM = location == 0 && body.hasPrefix("\u{FEFF}")
        let content = hasLeadingBOM ? body.dropFirst() : body[...]
        if location > 0 || Self.hasIndentedFrontmatterMarker(content) {
            text = "\n" + content
            base = hasLeadingBOM ? 0 : location - 1
            frontmatterRangeAtEOF = nil
        } else if reachesEOF, Self.hasMatchingFenceAtEOF(content),
                  let range = MarkdownFenceScanner.frontmatterRange(in: body), range.length == body.utf16.count
        {
            let start = hasLeadingBOM ? 1 : 0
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
        let marker = source.utf8.drop(while: { $0 == 0x20 || $0 == 0x09 })
        return marker.starts(with: "---".utf8) || marker.starts(with: "+++".utf8)
    }

    private static func hasMatchingFenceAtEOF(_ source: Substring) -> Bool {
        guard source.hasPrefix("---") || source.hasPrefix("+++") else { return false }
        let tail = source.utf8.reversed().drop(while: { $0 == 0x20 || $0 == 0x09 })
        guard tail.starts(with: source.utf8.prefix(3)) else { return false }
        let preceding = tail.dropFirst(3).first
        return preceding == 0x0A || preceding == 0x0D
    }

    /// Non-empty parser tokens at document offsets, ordered by start and, at a shared
    /// start, longest first.
    func documentTokens(_ tokens: [MarkdownSyntaxToken]) -> [MarkdownSyntaxToken] {
        let sorted = tokens
            .filter { $0.range.location != NSNotFound && $0.range.length > 0 }
            .sorted { lhs, rhs in
                if lhs.range.location != rhs.range.location {
                    return lhs.range.location < rhs.range.location
                }
                return lhs.range.length > rhs.range.length
            }
        guard base != 0 else { return sorted }
        return sorted.map { token in
            MarkdownSyntaxToken(
                kind: token.kind,
                range: NSRange(location: token.range.location + base, length: token.range.length)
            )
        }
    }
}

extension NSString {
    /// The line containing `index`, with its terminator. Only LF, CR and CRLF end a
    /// Markdown line; `lineRange(for:)` also splits at U+2028, U+2029 and U+0085, which
    /// CommonMark keeps inside the line.
    func markdownLineRange(containing index: Int) -> NSRange {
        guard length > 0 else {
            return NSRange(location: 0, length: 0)
        }
        var start = min(max(index, 0), length)
        // The line feed of a CRLF pair belongs to the line its carriage return ends.
        if start > 0, start < length, character(at: start) == 10, character(at: start - 1) == 13 {
            start -= 1
        }
        while start > 0 {
            let previous = character(at: start - 1)
            if previous == 10 || previous == 13 {
                break
            }
            start -= 1
        }
        var end = start
        while end < length {
            let unit = character(at: end)
            end += 1
            if unit == 10 {
                break
            }
            if unit == 13 {
                if end < length, character(at: end) == 10 {
                    end += 1
                }
                break
            }
        }
        return NSRange(location: start, length: end - start)
    }
}
