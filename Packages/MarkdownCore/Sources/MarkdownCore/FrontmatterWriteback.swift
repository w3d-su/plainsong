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
            else { root = nil; values = [:]; return }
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

    struct TopLevelEntry { let key: String; let startLine: Int; let span: TopLevelKeySpan; let valueNode: Node }
    struct TopLevelKeySpan { let key: String; let keyToken: String; let inlineValue: String }

    static func topLevelEntries(in parsed: ParsedMapping, lines: [String]) -> [TopLevelEntry] {
        guard let entries = parsed.root?.mapping else { return [] }
        return entries.compactMap { entry -> TopLevelEntry? in
            guard let key = entry.key.scalar?.string, let mark = entry.key.mark, mark.column == 1,
                  lines.indices.contains(mark.line - 1),
                  let span = topLevelKeySpan(in: lines[mark.line - 1]), span.key == key else { return nil }
            return TopLevelEntry(key: key, startLine: mark.line - 1, span: span, valueNode: entry.value)
        }.sorted { $0.startLine < $1.startLine }
    }

    static func valueSpanEndIndex(startingAt startIndex: Int, nextKeyLine: Int, in lines: [String]) -> Int {
        var end = min(nextKeyLine, lines.count)
        while end > startIndex + 1,
              lines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty || lines[end - 1].first == "#"
        {
            end -= 1
        }
        return end
    }

    static func replacing(
        rawYAML: String, original: ParsedMapping, key: String, value: FrontmatterValue, lineEnding: String
    ) throws -> String? {
        let sourceLines = yamlSourceLines(in: rawYAML), lines = sourceLines.map(String.init)
        if original.values[key] != nil {
            let entries = topLevelEntries(in: original, lines: lines)
            guard let idx = entries.firstIndex(where: { $0.key == key }) else { return nil }
            let entry = entries[idx]
            let endIdx = valueSpanEndIndex(
                startingAt: entry.startLine,
                nextKeyLine: idx + 1 < entries.count ? entries[idx + 1].startLine : lines.count, in: lines
            )
            let quoted = entry.span.inlineValue.hasPrefix("\"") || entry.span.inlineValue.hasPrefix("'")
            var replacement = try formattedLines(keyToken: entry.span.keyToken, value: value, quotesDate: quoted)
            try preserveComments(in: lines[entry.startLine ..< endIdx], rawYAML: rawYAML, replacement: &replacement)
            return rawYAML.replacingCharacters(
                in: sourceLines[entry.startLine].startIndex ..< sourceLines[endIdx - 1].endIndex,
                with: replacement.joined(separator: lineEnding)
            )
        }
        let added = try formattedLines(keyToken: formattedKey(key), value: value, quotesDate: false)
        let sep = rawYAML.isEmpty || sourceLines.last?.isEmpty == true ? "" : lineEnding
        return rawYAML + sep + added.joined(separator: lineEnding) + lineEnding
    }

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

    static func yamlSourceLines(in yaml: String) -> [Substring] {
        yaml.split(omittingEmptySubsequences: false) {
            $0 == "\n" || $0 == "\r" || $0 == "\r\n" || $0 == "\u{85}" || $0 == "\u{2028}" || $0 == "\u{2029}"
        }
    }

    private static func formattedLines(keyToken: String, value: FrontmatterValue, quotesDate: Bool) throws -> [String] {
        switch value {
        case let .bool(flag): ["\(keyToken): \(flag ? "true" : "false")"]
        case let .date(text): !quotesDate && isPlainRoundTrip(text) ? ["\(keyToken): \(text)"] :
            try ["\(keyToken): \(formattedScalar(text))"]
        case let .string(text): try ["\(keyToken): \(formattedScalar(text))"]
        case let .raw(text): ["\(keyToken): \(text)"]
        case let .stringList(vals): vals.isEmpty ? ["\(keyToken): []"] : try ["\(keyToken):"] + vals
            .map { try "  - \(formattedScalar($0))" }
        }
    }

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

    private static func topLevelKeySpan(in line: String) -> TopLevelKeySpan? {
        guard let first = line.first, !first.isWhitespace, first != "#" else { return nil }
        func isIndicator(_ idx: String.Index) -> Bool {
            let next = line.index(after: idx)
            return next == line.endIndex || line[next] == " " || line[next] == "\t"
        }
        let colonIdx: String.Index, keyToken: String, key: String
        if first == "\"" || first == "'" {
            guard let close = closingQuoteIndex(in: line, quote: first) else { return nil }
            let idx = line[line.index(after: close)...].firstIndex { $0 != " " && $0 != "\t" } ?? line.endIndex
            guard idx < line.endIndex, line[idx] == ":", isIndicator(idx) else { return nil }
            colonIdx = idx; keyToken = String(line[...close])
            guard let unquoted = try? Yams.load(yaml: keyToken) as? String else { return nil }
            key = unquoted
        } else {
            guard let idx = line.indices.first(where: { line[$0] == ":" && isIndicator($0) }) else { return nil }
            colonIdx = idx; keyToken = String(line[..<idx]).trimmingCharacters(in: .whitespaces); key = keyToken
        }
        guard !key.isEmpty else { return nil }
        return TopLevelKeySpan(
            key: key,
            keyToken: keyToken,
            inlineValue: String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
        )
    }

    private static func closingQuoteIndex(in line: String, quote: Character) -> String.Index? {
        var idx = line.index(after: line.startIndex)
        while idx < line.endIndex {
            let ch = line[idx]
            if quote == "\"", ch == "\\" {
                idx = line.index(after: idx); if idx < line.endIndex { idx = line.index(after: idx) }; continue
            }
            if ch == quote {
                let next = line.index(after: idx)
                if quote == "'", next < line.endIndex, line[next] == "'" { idx = line.index(after: next); continue }
                return idx
            }
            idx = line.index(after: idx)
        }
        return nil
    }

    private static func preserveComments(
        in replacedLines: ArraySlice<String>,
        rawYAML: String,
        replacement: inout [String]
    ) throws {
        guard replacedLines.contains(where: { $0.contains("#") }) else { return }
        try Array(rawYAML.utf8).withUnsafeBufferPointer { bytes in
            var parser = yaml_parser_t()
            try withUnsafeMutablePointer(to: &parser) { parser in
                guard yaml_parser_initialize(parser) != 0 else { throw ParseError.unreadableTokens }
                defer { yaml_parser_delete(parser) }
                yaml_parser_set_input_string(parser, bytes.baseAddress, bytes.count)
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
                            &&
                            (tok.data.scalar.style == YAML_LITERAL_SCALAR_STYLE || tok.data.scalar
                                .style == YAML_FOLDED_SCALAR_STYLE)
                        guard isBlock || pos < (tok.start_mark.line, tok.start_mark.column)
                            || tok.type == YAML_STREAM_END_TOKEN else { continue }
                        let before = scalars[..<idx], comment = String(scalars[idx...])
                        if lineIdx == replacedLines.startIndex {
                            let pad = String(String
                                .UnicodeScalarView(before.reversed().prefix { $0 == " " || $0 == "\t" }.reversed()))
                            replacement[0] += (pad.isEmpty ? " " : pad) + comment
                        } else {
                            replacement.append(String(before.prefix { $0 == " " || $0 == "\t" }) + comment)
                        }
                        break
                    }
                }
            }
        }
    }
}
