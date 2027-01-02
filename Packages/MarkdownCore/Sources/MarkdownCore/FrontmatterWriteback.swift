import CYaml
import Foundation
import Yams

/// Frontmatter AST line spans, comment preservation, and verified writeback.
extension Frontmatter {
    enum ParseError: Error, CustomStringConvertible {
        case notMapping, unsupportedKey, unreadableTokens
        var description: String {
            switch self {
            case .notMapping: "Frontmatter must be a YAML mapping."
            case .unsupportedKey: "Frontmatter mapping keys must be representable as strings."
            case .unreadableTokens: "Could not read YAML tokens while preserving comments."
            }
        }
    }

    struct ParsedMapping {
        let root: Node?, values: [String: Any]

        init(yaml: String) throws {
            guard !yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                root = nil
                values = [:]
                return
            }
            guard let node = try Yams.compose(yaml: yaml), node.mapping != nil else { throw ParseError.notMapping }
            try Self.validateMappingKeys(in: node)
            root = node
            if let mapping = node.any as? [String: Any] {
                values = mapping
            } else if let raw = node.any as? [AnyHashable: Any] {
                var out: [String: Any] = [:]
                for (rawKey, rawVal) in raw {
                    guard let key = rawKey as? String else { throw ParseError.notMapping }
                    out[key] = rawVal
                }
                values = out
            } else { throw ParseError.notMapping }
        }

        private static func validateMappingKeys(in node: Node) throws {
            switch node {
            case let .mapping(mapping):
                for (key, value) in mapping {
                    guard String.construct(from: key) != nil else { throw ParseError.unsupportedKey }
                    try validateMappingKeys(in: value)
                }
            case let .sequence(seq): for item in seq {
                    try validateMappingKeys(in: item)
                }
            case .scalar, .alias: break
            }
        }
    }

    struct TopLevelEntry {
        let key: String
        /// From the line of the key to the line after the last one of its value.
        let lines: Range<Int>
        let span: TopLevelKeySpan
        let valueNode: Node
    }

    /// One top-level `key: value` line of a block mapping.
    struct TopLevelKeySpan {
        /// The key as YAML loads it: `"title"` and `'title'` are both `title`.
        let key: String
        /// The key as the source spells it, quotes included.
        let keyToken: String
        /// The text after the `:` indicator, trimmed of spaces and tabs.
        let inlineValue: String
    }

    static func topLevelEntries(
        in parsed: ParsedMapping, rawYAML: String, lines: [String]
    ) throws -> [TopLevelEntry] {
        guard let entries = parsed.root?.mapping else { return [] }
        let comments = try commentLines(among: lines, in: rawYAML)
        // Every key ends the value above it, also one in a spelling that `topLevelKeySpan` does not read.
        let keyLines = entries.compactMap { $0.key.mark.map { $0.line - 1 } }.sorted()
        return entries.compactMap { entry -> TopLevelEntry? in
            guard let key = entry.key.scalar?.string, let mark = entry.key.mark, mark.column == 1,
                  lines.indices.contains(mark.line - 1),
                  let span = topLevelKeySpan(in: lines[mark.line - 1]), span.key == key else { return nil }
            let start = mark.line - 1
            let nextKey: Int = keyLines.first { $0 > start } ?? lines.count
            // `...` ends the document, so it is never part of a value.
            var end: Int = lines[..<min(nextKey, lines.count)].indices
                .first { $0 > start && isDocumentEnd(lines[$0]) } ?? min(nextKey, lines.count)
            while end > start + 1,
                  comments.contains(end - 1) || lines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty
            {
                end -= 1
            }
            return TopLevelEntry(key: key, lines: start ..< end, span: span, valueNode: entry.value)
        }
    }

    private static func isDocumentEnd(_ line: String) -> Bool {
        line.hasPrefix("...") && line.dropFirst(3).first.map { $0 == " " || $0 == "\t" } ?? true
    }

    /// The lines that hold only a comment. Inside a quoted or block scalar a line that starts with
    /// `#` is text, and only the scanner knows where such a value ends.
    private static func commentLines(among lines: [String], in rawYAML: String) throws -> Set<Int> {
        var comments = Set(lines.indices.filter {
            lines[$0].unicodeScalars.first { $0 != " " && $0 != "\t" } == "#"
        })
        guard !comments.isEmpty else { return [] }
        try withScanner(of: rawYAML) { parser in
            var tok = yaml_token_t()
            defer { yaml_token_delete(&tok) }
            repeat {
                yaml_token_delete(&tok)
                guard yaml_parser_scan(parser, &tok) != 0 else { throw ParseError.unreadableTokens }
                // A block scalar ends at the start of the line below its text.
                let end = tok.end_mark.column == 0 ? tok.end_mark.line : tok.end_mark.line + 1
                comments.subtract(tok.start_mark.line ..< end)
            } while tok.type != YAML_STREAM_END_TOKEN
        }
        return comments
    }

    static func replacing(
        rawYAML: String, original: ParsedMapping, key: String, value: FrontmatterValue, lineEnding: String
    ) throws -> String? {
        let sourceLines = yamlSourceLines(in: rawYAML), lines = sourceLines.map(String.init)
        if original.values[key] != nil {
            guard let entry = try topLevelEntries(in: original, rawYAML: rawYAML, lines: lines)
                .first(where: { $0.key == key }) else { return nil }
            let quoted = entry.span.inlineValue.hasPrefix("\"") || entry.span.inlineValue.hasPrefix("'")
            var replacement = try formattedLines(keyToken: entry.span.keyToken, value: value, quotesDate: quoted)
            try preserveComments(in: lines[entry.lines], rawYAML: rawYAML, replacement: &replacement)
            return rawYAML.replacingCharacters(
                in: sourceLines[entry.lines.lowerBound].startIndex ..< sourceLines[entry.lines.upperBound - 1].endIndex,
                with: replacement.joined(separator: lineEnding)
            )
        }
        let added = try formattedLines(keyToken: formattedKey(key), value: value, quotesDate: false)
        let sep = rawYAML.isEmpty || sourceLines.last?.isEmpty == true ? "" : lineEnding
        return rawYAML + sep + added.joined(separator: lineEnding) + lineEnding
    }

    /// Whether `updatedYAML` still parses, has exactly the original keys (plus `key` when it
    /// was appended), and loads `key` as `value`. This refuses writebacks the line-based
    /// rewrite cannot express, such as a key spelling it does not recognize.
    static func writebackReadsBack(_ updatedYAML: String, original: ParsedMapping, key: String,
                                   value: FrontmatterValue) -> Bool
    {
        guard let updated = try? ParsedMapping(yaml: updatedYAML),
              Set(updated.values.keys) == Set(original.values.keys).union([key]),
              let written = updated.values[key] else { return false }
        return switch value {
        case let .string(exp): (written as? String) == exp
        case let .bool(exp): (written as? Bool) == exp
        case let .stringList(exp): (written as? [Any])
            .map { $0.compactMap { $0 as? String } == exp && $0.count == exp.count } ?? false
        case let .date(exp): updated.root?[key]?.scalar?.string == exp && !(written is NSNull)
        case .raw: true
        }
    }

    /// LibYAML counts these five line breaks and treats CRLF as one break. Substrings
    /// keep the original indices so editing a field preserves every surrounding separator.
    static func yamlSourceLines(in yaml: String) -> [Substring] {
        yaml.split(omittingEmptySubsequences: false) {
            $0 == "\n" || $0 == "\r" || $0 == "\r\n" || $0 == "\u{85}" || $0 == "\u{2028}" || $0 == "\u{2029}"
        }
    }

    private static func formattedLines(keyToken: String, value: FrontmatterValue, quotesDate: Bool) throws -> [String] {
        switch value {
        case let .bool(flag): ["\(keyToken): \(flag ? "true" : "false")"]
        case let .date(text):
            !quotesDate && isPlainRoundTrip(text)
                ? ["\(keyToken): \(text)"]
                : try ["\(keyToken): \(formattedScalar(text))"]
        case let .string(text): try ["\(keyToken): \(formattedScalar(text))"]
        case let .raw(text): ["\(keyToken): \(text)"]
        case let .stringList(vals):
            vals.isEmpty
                ? ["\(keyToken): []"]
                : try ["\(keyToken):"] + vals.map { try "  - \(formattedScalar($0))" }
        }
    }

    /// A key appended to the block: plain when it is an ordinary identifier, else quoted.
    private static func formattedKey(_ key: String) throws -> String {
        let units = Array(key.utf16)
        let plain = units.first.map { $0.isASCIILetter || $0 == 0x5F } == true
            && units.dropFirst().allSatisfy { $0.isASCIILetter || $0.isASCIIDigit || $0 == 0x5F || $0 == 0x2D }
        return plain ? key : try formattedScalar(key)
    }

    private static func formattedScalar(_ value: String) throws -> String {
        let yaml = try Yams.serialize(node: .scalar(.init(value, Tag(.str), .doubleQuoted)), width: -1)
        return yaml.hasSuffix("\n") ? String(yaml.dropLast()) : yaml
    }

    private static func isPlainRoundTrip(_ value: String) -> Bool {
        guard !value.isEmpty, !value.contains(where: \.isNewline), value.trimmingCharacters(in: .whitespaces) == value,
              let map = (try? Yams.compose(yaml: "key: \(value)\n"))?.mapping, map.count == 1,
              let scalar = map.first?.value.scalar, scalar.style == .plain else { return false }
        return scalar.string == value
    }

    /// Reads the key of a top-level mapping line. A plain key ends at the first `:` that is
    /// followed by a space, a tab or the end of the line (`url: https://…` and `a:b: c` keep
    /// their colons); a quoted key ends at its closing quote and is unescaped by YAML itself.
    private static func topLevelKeySpan(in line: String) -> TopLevelKeySpan? {
        guard let first = line.first, !first.isWhitespace, first != "#" else { return nil }
        func isIndicator(_ idx: String.Index) -> Bool {
            let next = line.index(after: idx)
            return next == line.endIndex || line[next] == " " || line[next] == "\t"
        }
        let colonIdx: String.Index, keyToken: String, key: String
        if first == "\"" || first == "'" {
            guard let close = closingQuoteIndex(in: line, quote: first) else { return nil }
            let idx: String.Index = line[line.index(after: close)...].firstIndex { $0 != " " && $0 != "\t" } ?? line
                .endIndex
            guard idx < line.endIndex, line[idx] == ":", isIndicator(idx) else { return nil }
            colonIdx = idx
            keyToken = String(line[...close])
            guard let unquoted = try? Yams.load(yaml: keyToken) as? String else { return nil }
            key = unquoted
        } else {
            guard let idx = line.indices.first(where: { line[$0] == ":" && isIndicator($0) }) else { return nil }
            colonIdx = idx
            keyToken = String(line[..<idx]).trimmingCharacters(in: .whitespaces)
            key = keyToken
        }
        guard !key.isEmpty else { return nil }
        return TopLevelKeySpan(
            key: key,
            keyToken: keyToken,
            inlineValue: String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
        )
    }

    /// The closing quote of a quoted scalar starting at the line's first character: `\`
    /// escapes in double quotes, `''` stands for one quote in single quotes.
    private static func closingQuoteIndex(in line: String, quote: Character) -> String.Index? {
        var idx = line.index(after: line.startIndex)
        while idx < line.endIndex {
            let ch = line[idx]
            if quote == "\"", ch == "\\" {
                idx = line.index(after: idx)
                if idx < line.endIndex { idx = line.index(after: idx) }
                continue
            }
            if ch == quote {
                let next = line.index(after: idx)
                if quote == "'", next < line.endIndex, line[next] == "'" {
                    idx = line.index(after: next)
                    continue
                }
                return idx
            }
            idx = line.index(after: idx)
        }
        return nil
    }

    /// YAML discards comments on load. Use the same LibYAML scanner as Yams to
    /// distinguish them from hashes inside quoted, plain, or block scalar values.
    private static func preserveComments(
        in replacedLines: ArraySlice<String>,
        rawYAML: String,
        replacement: inout [String]
    ) throws {
        guard replacedLines.contains(where: { $0.contains("#") }) else { return }
        try withScanner(of: rawYAML) { parser in
            var tok = yaml_token_t()
            defer { yaml_token_delete(&tok) }
            for lineIdx in replacedLines.indices {
                let scalars = replacedLines[lineIdx].unicodeScalars
                for (col, idx) in scalars.indices.enumerated() where scalars[idx] == "#" {
                    let pos = (lineIdx, col)
                    while (tok.end_mark.line, tok.end_mark.column) <= pos {
                        guard tok.type != YAML_STREAM_END_TOKEN else { break }
                        yaml_token_delete(&tok)
                        guard yaml_parser_scan(parser, &tok) != 0 else { throw ParseError.unreadableTokens }
                    }
                    let isBlock = tok.type == YAML_SCALAR_TOKEN && tok.start_mark.line == lineIdx
                        && (tok.data.scalar.style == YAML_LITERAL_SCALAR_STYLE
                            || tok.data.scalar.style == YAML_FOLDED_SCALAR_STYLE)
                    guard isBlock || pos < (tok.start_mark.line, tok.start_mark.column)
                        || tok.type == YAML_STREAM_END_TOKEN else { continue }
                    let before = scalars[..<idx], comment = String(scalars[idx...])
                    if lineIdx == replacedLines.startIndex {
                        let pad = String(String.UnicodeScalarView(
                            before.reversed().prefix { $0 == " " || $0 == "\t" }.reversed()
                        ))
                        replacement[0] += (pad.isEmpty ? " " : pad) + comment
                    } else {
                        replacement.append(String(before.prefix { $0 == " " || $0 == "\t" }) + comment)
                    }
                    break
                }
            }
        }
    }

    /// Runs `body` with the LibYAML scanner at the start of `rawYAML`.
    private static func withScanner(
        of rawYAML: String, _ body: (UnsafeMutablePointer<yaml_parser_t>) throws -> Void
    ) throws {
        try Array(rawYAML.utf8).withUnsafeBufferPointer { bytes in
            var parser = yaml_parser_t()
            try withUnsafeMutablePointer(to: &parser) { parser in
                guard yaml_parser_initialize(parser) != 0 else { throw ParseError.unreadableTokens }
                defer { yaml_parser_delete(parser) }
                // LibYAML retains both addresses until scanning finishes.
                yaml_parser_set_input_string(parser, bytes.baseAddress, bytes.count)
                try body(parser)
            }
        }
    }
}
