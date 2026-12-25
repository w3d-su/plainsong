import Foundation
import Yams

public enum FrontmatterValue: Equatable, Sendable {
    case string(String)
    case date(String)
    case stringList([String])
    case bool(Bool)
    case raw(String)

    public var stringValue: String {
        switch self {
        case let .string(value), let .date(value), let .raw(value): value
        case let .stringList(values): values.joined(separator: ", ")
        case let .bool(value): value ? "true" : "false"
        }
    }

    public var isEditable: Bool {
        if case .raw = self { return false }
        return true
    }
}

public struct FrontmatterField: Identifiable, Equatable, Sendable {
    public let key: String
    public let value: FrontmatterValue
    public let rawValue: String?
    public var id: String {
        key
    }

    public var isEditable: Bool {
        value.isEditable
    }

    public init(key: String, value: FrontmatterValue, rawValue: String? = nil) {
        self.key = key
        self.value = value
        self.rawValue = rawValue
    }
}

public struct FrontmatterBlock: Equatable, Sendable {
    public enum Format: Equatable, Sendable {
        case yaml
        /// A leading `+++` block (Hugo, Zola); recognized as read-only.
        case toml
    }

    public let rawYAML: String
    public let fields: [FrontmatterField]
    public let lineEnding: String
    public let format: Format

    public var fieldValues: [String: FrontmatterValue] {
        Dictionary(uniqueKeysWithValues: fields.map { ($0.key, $0.value) })
    }

    public init(rawYAML: String, fields: [FrontmatterField], lineEnding: String, format: Format = .yaml) {
        self.rawYAML = rawYAML
        self.fields = fields
        self.lineEnding = lineEnding
        self.format = format
    }
}

public struct FrontmatterError: Equatable, Sendable {
    public let message: String
    public init(message: String) {
        self.message = message
    }
}

public struct FrontmatterParseResult: Equatable, Sendable {
    public let block: FrontmatterBlock?
    public let error: FrontmatterError?
    public var hasFrontmatter: Bool {
        block != nil
    }

    public var isMalformed: Bool {
        error != nil
    }

    public init(block: FrontmatterBlock?, error: FrontmatterError? = nil) {
        self.block = block
        self.error = error
    }
}

public enum Frontmatter {
    /// Strict `YYYY-MM-DD` Gregorian calendar date check without regex or `Calendar` allocation.
    public static func isPlainCalendarDate(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 10, bytes[4] == 0x2D, bytes[7] == 0x2D else { return false }
        func digits(_ range: Range<Int>) -> Int? {
            var total = 0
            for idx in range {
                let byte = bytes[idx]
                guard byte >= 0x30, byte <= 0x39 else { return nil }
                total = total * 10 + Int(byte - 0x30)
            }
            return total
        }
        guard let year = digits(0 ..< 4), let month = digits(5 ..< 7), let day = digits(8 ..< 10),
              (1 ... 12).contains(month), day >= 1
        else { return false }
        let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let daysInMonth = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        return day <= daysInMonth[month - 1]
    }

    /// Returns the frontmatter `title` string when `source` has valid YAML frontmatter with a non-blank string title.
    public static func exportTitle(from source: String) -> String? {
        let parsed = parse(source)
        guard !parsed.isMalformed,
              case let .string(title)? = parsed.block?.fields.first(where: { $0.key == "title" })?.value,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return title
    }

    public static func parse(_ text: String) -> FrontmatterParseResult {
        guard let bounds = scanFences(in: text) else { return FrontmatterParseResult(block: nil) }
        let rawYAML = String(text[bounds.content])
        if !bounds.isClosed {
            return FrontmatterParseResult(
                block: FrontmatterBlock(rawYAML: rawYAML, fields: [], lineEnding: bounds.lineEnding),
                error: FrontmatterError(message: "Missing closing frontmatter delimiter.")
            )
        }
        if bounds.isTOML {
            return FrontmatterParseResult(
                block: FrontmatterBlock(rawYAML: rawYAML, fields: [], lineEnding: bounds.lineEnding, format: .toml),
                error: FrontmatterError(message: "TOML frontmatter is read-only here. Edit it in the source.")
            )
        }
        return parseClosedBlock(rawYAML, lineEnding: bounds.lineEnding)
    }

    /// The source through its closing delimiter, or the complete text for an unclosed YAML block.
    public static func determiningPrefix(of text: String) -> String {
        MarkdownFenceScanner.withScanUnits(of: text) { units in
            guard let block = units.leadingFrontmatter() else { return "" }
            guard block.isClosed else { return block.marker == 0x2D ? text : "" }
            return String(text[..<units.stringIndex(at: block.closingEnd, in: text)])
        }
    }

    /// The first body position after a closed YAML or TOML block, without parsing its fields.
    public static func bodyStart(
        in text: String
    ) -> (utf16Offset: Int, lineEnding: String, needsLineEnding: Bool)? { // swiftlint:disable:this large_tuple
        guard let bounds = scanFences(in: text), bounds.isClosed else { return nil }
        let needsLineEnding = bounds.closingEnd == bounds.end
        return (
            text.utf16.distance(from: text.startIndex, to: bounds.end),
            needsLineEnding ? bounds.lineEnding : String(text[bounds.closingEnd ..< bounds.end]),
            needsLineEnding
        )
    }

    public static func updating(_ text: String, key: String, value: FrontmatterValue) -> String? {
        guard let bounds = scanFences(in: text), bounds.isClosed, !bounds.isTOML else { return nil }
        let rawYAML = String(text[bounds.content])
        guard let original = try? ParsedMapping(yaml: rawYAML),
              let updatedYAML = try? replacing(
                  rawYAML: rawYAML, original: original, key: key, value: value, lineEnding: bounds.lineEnding
              ),
              writebackReadsBack(updatedYAML, original: original, key: key, value: value)
        else { return nil }
        let opener = text.hasPrefix("\u{FEFF}") ? "\u{FEFF}---" : "---"
        return opener + bounds.lineEnding + updatedYAML + "---" + text[bounds.closingEnd...]
    }

    public static func insertingDefaultBlock(into text: String, date: String) -> String {
        let lineEnding = preferredLineEnding(in: text)
        let frontmatter = ["---", "title: \"\"", "date: \(date)", "tags: []", "draft: false", "---"]
            .joined(separator: lineEnding)
        if text.hasPrefix("\u{FEFF}") { return "\u{FEFF}" + frontmatter + lineEnding + text.dropFirst() }
        return frontmatter + lineEnding + text
    }
}

private extension Frontmatter {
    struct Bounds {
        let content: Range<String.Index>
        let lineEnding: String
        let closingEnd: String.Index
        let end: String.Index
        let isTOML: Bool
        var isClosed: Bool {
            content.upperBound < closingEnd
        }
    }

    static func parseClosedBlock(_ rawYAML: String, lineEnding: String) -> FrontmatterParseResult {
        do {
            let parsed = try ParsedMapping(yaml: rawYAML)
            let lines = yamlSourceLines(in: rawYAML).map(String.init)
            var remaining = Set(parsed.values.keys)
            var fields: [FrontmatterField] = []
            let topEntries = topLevelEntries(in: parsed, lines: lines)
            for (idx, entry) in topEntries.enumerated() where remaining.contains(entry.key) {
                let nextKeyLine = idx + 1 < topEntries.count ? topEntries[idx + 1].startLine : lines.count
                let end = valueSpanEndIndex(startingAt: entry.startLine, nextKeyLine: nextKeyLine, in: lines)
                let raw = end == entry.startLine + 1
                    ? (entry.valueNode.scalar?.string ?? entry.span.inlineValue)
                    : lines[(entry.startLine + 1) ..< end].joined(separator: lineEnding)
                fields.append(FrontmatterField(
                    key: entry.key,
                    value: frontmatterValue(for: entry.key, in: parsed, valueNode: entry.valueNode, rawValue: raw),
                    rawValue: raw
                ))
                remaining.remove(entry.key)
            }
            for key in remaining.sorted() {
                fields.append(FrontmatterField(
                    key: key,
                    value: frontmatterValue(for: key, in: parsed, valueNode: parsed.root?[key], rawValue: nil),
                    rawValue: nil
                ))
            }
            return FrontmatterParseResult(
                block: FrontmatterBlock(rawYAML: rawYAML, fields: fields, lineEnding: lineEnding)
            )
        } catch {
            return FrontmatterParseResult(
                block: FrontmatterBlock(rawYAML: rawYAML, fields: [], lineEnding: lineEnding),
                error: FrontmatterError(message: String(describing: error))
            )
        }
    }

    static func scanFences(in text: String) -> Bounds? {
        MarkdownFenceScanner.withScanUnits(of: text) { units in
            guard let block = units.leadingFrontmatter(), block.isClosed || block.marker == 0x2D else { return nil }
            let start = units.stringIndex(at: block.contentStart, in: text)
            let openingEnd = units.stringIndex(at: block.openingEnd, in: text)
            return Bounds(
                content: start ..< units.stringIndex(at: block.closingLineStart, in: text),
                lineEnding: openingEnd == start ? "\n" : String(text[openingEnd ..< start]),
                closingEnd: units.stringIndex(at: block.closingEnd, in: text),
                end: units.stringIndex(at: block.end, in: text),
                isTOML: block.marker == 0x2B
            )
        }
    }

    static func frontmatterValue(
        for key: String, in parsed: ParsedMapping, valueNode: Node?, rawValue: String?
    ) -> FrontmatterValue {
        let yamlValue = parsed.values[key]
        if let value = yamlValue as? Bool { return .bool(value) }
        if let values = yamlValue as? [Any] {
            return scalarStrings(from: values).map(FrontmatterValue.stringList) ?? .raw(rawValue ?? "")
        }
        if key == "date" {
            return (valueNode?.scalar ?? parsed.root?[key]?.scalar).map { .date($0.string) } ?? .raw(rawValue ?? "")
        }
        if key == "tags" {
            return (valueNode?.scalar ?? parsed.root?[key]?.scalar).map { .stringList(splitTags($0.string)) }
                ?? .raw(rawValue ?? "")
        }
        if key == "draft", let scalar = valueNode?.scalar ?? parsed.root?[key]?.scalar, scalar.style == .plain {
            switch scalar.string.lowercased() {
            case "true": return .bool(true)
            case "false": return .bool(false)
            default: break
            }
        }
        if let value = yamlValue as? String { return .string(value) }
        return .raw(rawValue ?? "")
    }

    static func scalarStrings(from values: [Any]) -> [String]? {
        var result: [String] = []
        result.reserveCapacity(values.count)
        for value in values {
            switch value {
            case let str as String: result.append(str)
            case let flag as Bool: result.append(flag ? "true" : "false")
            case let intVal as Int: result.append(String(intVal))
            case let doubleVal as Double: result.append(String(doubleVal))
            case let floatVal as Float: result.append(String(floatVal))
            default: return nil
            }
        }
        return result
    }
}
