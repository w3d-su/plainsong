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
        let root: Node?
        let values: [String: Any]

        init(yaml: String) throws {
            if yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                root = nil
                values = [:]
            } else {
                guard let node = try Yams.compose(yaml: yaml), node.mapping != nil else { throw ParseError.notMapping }
                try Self.validateMappingKeys(in: node)
                root = node
                values = try Frontmatter.mappingValues(from: node.any)
            }
        }

        private static func validateMappingKeys(in node: Node) throws {
            switch node {
            case let .mapping(mapping):
                for (key, value) in mapping {
                    guard String.construct(from: key) != nil else { throw ParseError.unsupportedKey }
                    try validateMappingKeys(in: value)
                }
            case let .sequence(sequence):
                for item in sequence {
                    try validateMappingKeys(in: item)
                }
            case .scalar, .alias: break
            }
        }
    }

    struct TopLevelEntry {
        let key: String
        let startLine: Int
        let span: TopLevelKeySpan
        let valueNode: Node
    }

    struct TopLevelKeySpan {
        let key: String
        let keyToken: String
        let inlineValue: String
        var hasQuotedInlineValue: Bool {
            inlineValue.hasPrefix("\"") || inlineValue.hasPrefix("'")
        }
    }

    static func topLevelEntries(in parsed: ParsedMapping, lines: [String]) -> [TopLevelEntry] {
        guard let entries = parsed.root?.mapping else { return [] }
        var result: [TopLevelEntry] = []
        for entry in entries {
            guard let key = entry.key.scalar?.string,
                  let mark = entry.key.mark, mark.column == 1, lines.indices.contains(mark.line - 1),
                  let span = topLevelKeySpan(in: lines[mark.line - 1]), span.key == key
            else { continue }
            result.append(TopLevelEntry(key: key, startLine: mark.line - 1, span: span, valueNode: entry.value))
        }
        return result.sorted { $0.startLine < $1.startLine }
    }

    /// Derives a field's line span from `Yams.compose` entry boundaries so zero-indented
    /// sequences (`tags:\n- a`) and block scalars with internal blank lines stay intact,
    /// while trailing blank lines and column-0 comments between keys stay untouched.
    static func valueSpanEndIndex(startingAt startIndex: Int, nextKeyLine: Int, in lines: [String]) -> Int {
        var end = min(nextKeyLine, lines.count)
        while end > startIndex + 1 {
            let line = lines[end - 1]
            let isBlank = line.trimmingCharacters(in: .whitespaces).isEmpty
            let isTopLevelComment = line.first == "#"
            if isBlank || isTopLevelComment {
                end -= 1
            } else {
                break
            }
        }
        return end
    }

    static func replacing(
        rawYAML: String, original: ParsedMapping, key: String, value: FrontmatterValue, lineEnding: String
    ) throws -> String? {
        let sourceLines = yamlSourceLines(in: rawYAML)
        let lines = sourceLines.map(String.init)
        if original.values[key] != nil {
            let entries = topLevelEntries(in: original, lines: lines)
            guard let idx = entries.firstIndex(where: { $0.key == key }) else { return nil }
            let entry = entries[idx]
            let nextKeyLine = idx + 1 < entries.count ? entries[idx + 1].startLine : lines.count
            let endIndex = valueSpanEndIndex(startingAt: entry.startLine, nextKeyLine: nextKeyLine, in: lines)
            var replacementLines = try formattedLines(
                keyToken: entry.span.keyToken, value: value, quotesDate: entry.span.hasQuotedInlineValue
            )
            try preserveComments(
                in: lines[entry.startLine ..< endIndex],
                rawYAML: rawYAML,
                replacement: &replacementLines
            )
            let range = sourceLines[entry.startLine].startIndex ..< sourceLines[endIndex - 1].endIndex
            return rawYAML.replacingCharacters(in: range, with: replacementLines.joined(separator: lineEnding))
        }
        let added = try formattedLines(keyToken: formattedKey(key), value: value, quotesDate: false)
        let separator = rawYAML.isEmpty || sourceLines.last?.isEmpty == true ? "" : lineEnding
        return rawYAML + separator + added.joined(separator: lineEnding) + lineEnding
    }

    static func writebackReadsBack(
        _ updatedYAML: String, original: ParsedMapping, key: String, value: FrontmatterValue
    ) -> Bool {
        guard let updated = try? ParsedMapping(yaml: updatedYAML),
              Set(updated.values.keys) == Set(original.values.keys).union([key]),
              let written = updated.values[key]
        else { return false }
        return switch value {
        case let .string(expected): (written as? String) == expected
        case let .bool(expected): (written as? Bool) == expected
        case let .stringList(expected):
            (written as? [Any])
                .map { $0.compactMap { $0 as? String } == expected && $0.count == expected.count } ?? false
        case let .date(expected): updated.root?[key]?.scalar?.string == expected && !(written is NSNull)
        case .raw: true
        }
    }

    static func formattedLines(keyToken: String, value: FrontmatterValue, quotesDate: Bool) throws -> [String] {
        switch value {
        case let .bool(flag): ["\(keyToken): \(flag ? "true" : "false")"]
        case let .date(text):
            if !quotesDate, isPlainScalarRoundTrip(text) {
                ["\(keyToken): \(text)"]
            } else {
                try ["\(keyToken): \(formattedScalar(text))"]
            }
        case let .string(text): try ["\(keyToken): \(formattedScalar(text))"]
        case let .raw(text): ["\(keyToken): \(text)"]
        case let .stringList(values):
            values.isEmpty ? ["\(keyToken): []"] : try ["\(keyToken):"] + values
                .map { try "  - \(formattedScalar($0))" }
        }
    }

    static func formattedKey(_ key: String) throws -> String {
        let bytes = Array(key.utf8)
        let isPlain = !bytes.isEmpty
            && ((bytes[0] >= 0x41 && bytes[0] <= 0x5A) || (bytes[0] >= 0x61 && bytes[0] <= 0x7A) || bytes[0] == 0x5F)
            && bytes.dropFirst().allSatisfy {
                ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                    || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5F || $0 == 0x2D
            }
        return isPlain ? key : try formattedScalar(key)
    }

    static func formattedScalar(_ value: String) throws -> String {
        let yaml = try Yams.serialize(node: .scalar(.init(value, Tag(.str), .doubleQuoted)), width: -1)
        return yaml.hasSuffix("\n") ? String(yaml.dropLast()) : yaml
    }

    static func isPlainScalarRoundTrip(_ value: String) -> Bool {
        guard !value.isEmpty, !value.contains(where: \.isNewline),
              value.trimmingCharacters(in: .whitespaces) == value,
              let node = try? Yams.compose(yaml: "key: \(value)\n"),
              let mapping = node.mapping, mapping.count == 1,
              let scalar = mapping.first?.value.scalar, scalar.style == .plain
        else { return false }
        return scalar.string == value
    }

    static func splitTags(_ rawValue: String) -> [String] {
        rawValue.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func topLevelKeySpan(in line: String) -> TopLevelKeySpan? {
        guard let first = line.first, !first.isWhitespace, first != "#" else { return nil }
        let colonIndex: String.Index
        let keyToken: String
        if first == "\"" || first == "'" {
            guard let close = closingQuoteIndex(in: line, quote: first) else { return nil }
            var index = line.index(after: close)
            while index < line.endIndex, line[index] == " " || line[index] == "\t" {
                index = line.index(after: index)
            }
            guard index < line.endIndex, line[index] == ":", isMappingIndicator(at: index, in: line) else { return nil }
            colonIndex = index
            keyToken = String(line[...close])
        } else {
            guard let index = line.indices.first(where: { line[$0] == ":" && isMappingIndicator(at: $0, in: line) })
            else { return nil }
            colonIndex = index
            keyToken = String(line[..<index]).trimmingCharacters(in: .whitespaces)
        }
        let key: String
        if first == "\"" || first == "'" {
            guard let unquoted = try? Yams.load(yaml: keyToken) as? String else { return nil }
            key = unquoted
        } else {
            key = keyToken
        }
        guard !key.isEmpty else { return nil }
        let inlineValue = String(line[line.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
        return TopLevelKeySpan(key: key, keyToken: keyToken, inlineValue: inlineValue)
    }

    static func yamlSourceLines(in yaml: String) -> [Substring] {
        yaml.split(omittingEmptySubsequences: false) {
            $0 == "\n" || $0 == "\r" || $0 == "\r\n" || $0 == "\u{85}" || $0 == "\u{2028}" || $0 == "\u{2029}"
        }
    }

    static func preferredLineEnding(in text: String) -> String {
        text.contains("\r\n") ? "\r\n" : (text.contains("\r") ? "\r" : "\n")
    }

    private static func mappingValues(from loaded: Any?) throws -> [String: Any] {
        if let mapping = loaded as? [String: Any] { return mapping }
        if let mapping = loaded as? [AnyHashable: Any] {
            var out: [String: Any] = [:]
            for (rawKey, rawVal) in mapping {
                guard let keyString = rawKey as? String else { throw ParseError.notMapping }
                out[keyString] = rawVal
            }
            return out
        }
        throw ParseError.notMapping
    }

    private static func isMappingIndicator(at index: String.Index, in line: String) -> Bool {
        let next = line.index(after: index)
        return next == line.endIndex || line[next] == " " || line[next] == "\t"
    }

    private static func closingQuoteIndex(in line: String, quote: Character) -> String.Index? {
        var index = line.index(after: line.startIndex)
        while index < line.endIndex {
            let ch = line[index]
            if quote == "\"", ch == "\\" {
                index = line.index(after: index)
                if index < line.endIndex { index = line.index(after: index) }
                continue
            }
            if ch == quote {
                let next = line.index(after: index)
                if quote == "'", next < line.endIndex, line[next] == "'" { index = line.index(after: next); continue }
                return index
            }
            index = line.index(after: index)
        }
        return nil
    }

    private static func preserveComments(
        in replacedLines: ArraySlice<String>, rawYAML: String, replacement: inout [String]
    ) throws {
        guard replacedLines.contains(where: { $0.contains("#") }) else { return }
        try Array(rawYAML.utf8).withUnsafeBufferPointer { bytes in
            var parser = yaml_parser_t()
            try withUnsafeMutablePointer(to: &parser) { parser in
                guard yaml_parser_initialize(parser) != 0 else { throw ParseError.unreadableTokens }
                defer { yaml_parser_delete(parser) }
                yaml_parser_set_input_string(parser, bytes.baseAddress, bytes.count)
                var token = yaml_token_t()
                defer { yaml_token_delete(&token) }
                for lineIndex in replacedLines.indices {
                    let scalars = replacedLines[lineIndex].unicodeScalars
                    for (column, index) in scalars.indices.enumerated() where scalars[index] == "#" {
                        let pos = (lineIndex, column)
                        while (token.end_mark.line, token.end_mark.column) <= pos {
                            guard token.type != YAML_STREAM_END_TOKEN else { break }
                            yaml_token_delete(&token)
                            guard yaml_parser_scan(parser, &token) != 0 else { throw ParseError.unreadableTokens }
                        }
                        let isBlockHeader = token.type == YAML_SCALAR_TOKEN && token.start_mark.line == lineIndex
                            && (token.data.scalar.style == YAML_LITERAL_SCALAR_STYLE
                                || token.data.scalar.style == YAML_FOLDED_SCALAR_STYLE)
                        guard isBlockHeader || pos < (token.start_mark.line, token.start_mark.column)
                            || token.type == YAML_STREAM_END_TOKEN else { continue }
                        let before = scalars[..<index]
                        let comment = String(scalars[index...])
                        if lineIndex == replacedLines.startIndex {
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
    }
}
