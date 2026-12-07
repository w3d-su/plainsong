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
        case let .string(value), let .date(value), let .raw(value):
            value
        case let .stringList(values):
            values.joined(separator: ", ")
        case let .bool(value):
            value ? "true" : "false"
        }
    }

    public var isEditable: Bool {
        switch self {
        case .bool, .date, .string, .stringList:
            true
        case .raw:
            false
        }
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
        /// A leading `+++` block (Hugo, Zola). It is recognized so the inspector neither
        /// offers to add a second block above it nor parses or rewrites it.
        case toml
    }

    /// The source between the block's fences (TOML source when `format` is `.toml`).
    public let rawYAML: String
    public let fields: [FrontmatterField]
    public let lineEnding: String
    public let format: Format

    public var fieldValues: [String: FrontmatterValue] {
        Dictionary(uniqueKeysWithValues: fields.map { ($0.key, $0.value) })
    }

    public init(
        rawYAML: String,
        fields: [FrontmatterField],
        lineEnding: String,
        format: Format = .yaml
    ) {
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
    public static func isPlainCalendarDate(_ value: String) -> Bool {
        guard value.range(
            of: #"^\d{4}-\d{2}-\d{2}$"#,
            options: .regularExpression
        ) != nil else {
            return false
        }

        let parts = value.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2])
        else {
            return false
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let components = DateComponents(
            calendar: calendar,
            timeZone: calendar.timeZone,
            year: year,
            month: month,
            day: day
        )
        guard let date = calendar.date(from: components) else { return false }

        let resolved = calendar.dateComponents([.year, .month, .day], from: date)
        return resolved.year == year && resolved.month == month && resolved.day == day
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
                block: FrontmatterBlock(
                    rawYAML: rawYAML,
                    fields: [],
                    lineEnding: bounds.lineEnding,
                    format: .toml
                ),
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
    public static func bodyStart(in text: String) -> (utf16Offset: Int, lineEnding: String, needsLineEnding: Bool)? {
        guard let bounds = scanFences(in: text), bounds.isClosed else { return nil }
        let needsLineEnding = bounds.closingEnd == bounds.end
        return (text.utf16.distance(from: text.startIndex, to: bounds.end),
                needsLineEnding ? bounds.lineEnding : String(text[bounds.closingEnd ..< bounds.end]), needsLineEnding)
    }

    /// Rewrites one key of a closed YAML block, or returns `nil` when the block cannot be
    /// parsed or the edit would not read back as `value` (a duplicate key, a lost key, or
    /// a value YAML would load as another type or structure).
    public static func updating(_ text: String, key: String, value: FrontmatterValue) -> String? {
        guard let bounds = scanFences(in: text), bounds.isClosed, !bounds.isTOML else { return nil }
        let rawYAML = String(text[bounds.content])
        guard let original = try? ParsedMapping(yaml: rawYAML),
              let updatedYAML = try? replacing(rawYAML: rawYAML, original: original, key: key, value: value,
                                               lineEnding: bounds.lineEnding),
              writebackReadsBack(updatedYAML, original: original, key: key, value: value)
        else { return nil }
        let opener = text.hasPrefix("\u{FEFF}") ? "\u{FEFF}---" : "---"
        return opener + bounds.lineEnding + updatedYAML + "---" + text[bounds.closingEnd...]
    }

    public static func insertingDefaultBlock(into text: String, date: String) -> String {
        let lineEnding = preferredLineEnding(in: text)
        let frontmatter = [
            "---",
            "title: \"\"",
            "date: \(date)",
            "tags: []",
            "draft: false",
            "---",
        ].joined(separator: lineEnding)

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
            func field(_ key: String, rawValue: String?) -> FrontmatterField {
                FrontmatterField(
                    key: key,
                    value: frontmatterValue(for: key, in: parsed, rawValue: rawValue),
                    rawValue: rawValue
                )
            }
            var remaining = Set(parsed.values.keys)
            var fields: [FrontmatterField] = []
            if let entries = parsed.root?.mapping {
                for entry in entries {
                    guard let key = entry.key.scalar?.string, remaining.contains(key),
                          let mark = entry.key.mark, mark.column == 1, lines.indices.contains(mark.line - 1),
                          let span = topLevelKeySpan(in: lines[mark.line - 1]), span.key == key else { continue }
                    let start = mark.line - 1
                    let end = valueSpanEndIndex(startingAt: start, in: lines)
                    let raw = end == start + 1 ? unquotedScalar(span.inlineValue)
                        : lines[(start + 1) ..< end].joined(separator: lineEnding)
                    fields.append(field(key, rawValue: raw))
                    remaining.remove(key)
                }
            }
            fields += remaining.sorted().map { field($0, rawValue: nil) }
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

    /// Fences match the preview's `remark-frontmatter` gate (`preview-src/src/frontmatter.ts`)
    /// and the editor's fence scanner: `---` at the very start, then only spaces or tabs on
    /// that line; the first later line of `---` and optional spaces or tabs closes it. A
    /// closed `+++` block is TOML. Disagreeing here let the inspector offer Add over a block
    /// the editor already highlighted as frontmatter, inserting a second block above it.
    static func scanFences(in text: String) -> Bounds? {
        MarkdownFenceScanner.withScanUnits(of: text) { units in
            guard let block = units.leadingFrontmatter(), block.isClosed || block.marker == 0x2D else { return nil }
            let start = units.stringIndex(at: block.contentStart, in: text)
            let openingEnd = units.stringIndex(at: block.openingEnd, in: text)
            return Bounds(content: start ..< units.stringIndex(at: block.closingLineStart, in: text),
                          lineEnding: openingEnd == start ? "\n" : String(text[openingEnd ..< start]),
                          closingEnd: units.stringIndex(at: block.closingEnd, in: text),
                          end: units.stringIndex(at: block.end, in: text), isTOML: block.marker == 0x2B)
        }
    }

    static func frontmatterValue(for key: String, in parsed: ParsedMapping, rawValue: String?) -> FrontmatterValue {
        let yamlValue = parsed.values[key]
        if let value = yamlValue as? Bool {
            return .bool(value)
        }

        if let values = yamlValue as? [Any] {
            if let scalarValues = scalarStrings(from: values) {
                return .stringList(scalarValues)
            }
            return .raw(rawValue ?? "")
        }

        if let values = yamlValue as? [String] {
            return .stringList(values)
        }

        if key == "date" {
            return parsed.root?[key]?.scalar.map { .date($0.string) } ?? .raw(rawValue ?? "")
        }

        if key == "tags" {
            return parsed.root?[key]?.scalar.map { .stringList(splitTags($0.string)) } ?? .raw(rawValue ?? "")
        }

        if key == "draft", let rawValue {
            switch rawValue.lowercased() {
            case "true":
                return .bool(true)
            case "false":
                return .bool(false)
            default:
                break
            }
        }

        if let value = yamlValue as? String {
            return .string(value)
        }

        return .raw(rawValue ?? "")
    }

    static func scalarStrings(from values: [Any]) -> [String]? {
        var scalarValues: [String] = []
        for value in values {
            switch value {
            case let value as String:
                scalarValues.append(value)
            case let value as Bool:
                scalarValues.append(value ? "true" : "false")
            case let value as Int:
                scalarValues.append(String(value))
            case let value as Double:
                scalarValues.append(String(value))
            case let value as Float:
                scalarValues.append(String(value))
            default:
                return nil
            }
        }
        return scalarValues
    }
}
