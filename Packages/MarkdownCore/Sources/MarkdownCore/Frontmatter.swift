import Foundation
import Yams

public enum FrontmatterValue: Equatable, Sendable {
    case string(String), date(String), stringList([String]), bool(Bool), raw(String)

    public var stringValue: String {
        switch self {
        case let .string(val), let .date(val), let .raw(val): val
        case let .stringList(vals): vals.joined(separator: ", ")
        case let .bool(val): val ? "true" : "false"
        }
    }

    public var isEditable: Bool {
        if case .raw = self { return false }
        return true
    }
}

public struct FrontmatterField: Identifiable, Equatable, Sendable {
    public let key: String, value: FrontmatterValue, rawValue: String?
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
    public enum Format: Equatable, Sendable { case yaml, toml }
    public let rawYAML: String, fields: [FrontmatterField], lineEnding: String, format: Format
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
    public let block: FrontmatterBlock?, error: FrontmatterError?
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
        let bytes = Array(value.utf8)
        guard bytes.count == 10, bytes[4] == 0x2D, bytes[7] == 0x2D else { return false }
        func digits(_ range: Range<Int>) -> Int? {
            var total = 0
            for idx in range {
                guard bytes[idx] >= 0x30, bytes[idx] <= 0x39 else { return nil }
                total = total * 10 + Int(bytes[idx] - 0x30)
            }
            return total
        }
        guard let year = digits(0 ..< 4), let month = digits(5 ..< 7), let day = digits(8 ..< 10),
              (1 ... 12).contains(month), day >= 1 else { return false }
        let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
        return day <= [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
    }

    public static func exportTitle(from source: String) -> String? {
        let parsed = parse(source)
        guard !parsed.isMalformed,
              case let .string(title)? = parsed.block?.fields.first(where: { $0.key == "title" })?.value,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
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
            return block.isClosed
                ? String(text[..<units.stringIndex(at: block.closingEnd, in: text)])
                : (block.marker == 0x2D ? text : "")
        }
    }

    /// The first body position after a closed YAML or TOML block, without parsing its fields.
    public static func bodyStart(
        in text: String
    ) -> (utf16Offset: Int, lineEnding: String, needsLineEnding: Bool)? { // swiftlint:disable:this large_tuple
        guard let bounds = scanFences(in: text), bounds.isClosed else { return nil }
        let needs = bounds.closingEnd == bounds.end
        return (
            text.utf16.distance(from: text.startIndex, to: bounds.end),
            needs ? bounds.lineEnding : String(text[bounds.closingEnd ..< bounds.end]), needs
        )
    }

    /// Rewrites one key of a closed YAML block, or returns `nil` when the block cannot be
    /// parsed or the edit would not read back as `value` (a duplicate key, a lost key, or
    /// a value YAML would load as another type or structure).
    public static func updating(_ text: String, key: String, value: FrontmatterValue) -> String? {
        guard let bounds = scanFences(in: text), bounds.isClosed, !bounds.isTOML else { return nil }
        let rawYAML = String(text[bounds.content])
        guard let orig = try? ParsedMapping(yaml: rawYAML),
              let updated = try? replacing(
                  rawYAML: rawYAML,
                  original: orig,
                  key: key,
                  value: value,
                  lineEnding: bounds.lineEnding
              ),
              writebackReadsBack(updated, original: orig, key: key, value: value) else { return nil }
        return (text.hasPrefix("\u{FEFF}") ? "\u{FEFF}---" : "---")
            + bounds.lineEnding
            + updated
            + "---"
            + text[bounds.closingEnd...]
    }

    public static func insertingDefaultBlock(into text: String, date: String) -> String {
        let le = text.contains("\r\n") ? "\r\n" : (text.contains("\r") ? "\r" : "\n")
        let fm = ["---", "title: \"\"", "date: \(date)", "tags: []", "draft: false", "---"].joined(separator: le)
        return text.hasPrefix("\u{FEFF}") ? "\u{FEFF}" + fm + le + text.dropFirst() : fm + le + text
    }

    private struct Bounds {
        let content: Range<String.Index>, lineEnding: String, closingEnd: String.Index, end: String.Index, isTOML: Bool
        var isClosed: Bool {
            content.upperBound < closingEnd
        }
    }

    private static func scanFences(in text: String) -> Bounds? {
        MarkdownFenceScanner.withScanUnits(of: text) { units in
            guard let block = units.leadingFrontmatter(), block.isClosed || block.marker == 0x2D else { return nil }
            let start = units.stringIndex(at: block.contentStart, in: text)
            let openEnd = units.stringIndex(at: block.openingEnd, in: text)
            return Bounds(
                content: start ..< units.stringIndex(at: block.closingLineStart, in: text),
                lineEnding: openEnd == start ? "\n" : String(text[openEnd ..< start]),
                closingEnd: units.stringIndex(at: block.closingEnd, in: text),
                end: units.stringIndex(at: block.end, in: text), isTOML: block.marker == 0x2B
            )
        }
    }

    private static func parseClosedBlock(_ rawYAML: String, lineEnding: String) -> FrontmatterParseResult {
        do {
            let parsed = try ParsedMapping(yaml: rawYAML), lines = yamlSourceLines(in: rawYAML).map(String.init)
            var rem = Set(parsed.values.keys), fields: [FrontmatterField] = []
            for entry in try topLevelEntries(in: parsed, rawYAML: rawYAML, lines: lines)
                where rem.remove(entry.key) != nil
            {
                let raw = entry.lines.count == 1
                    ? (entry.valueNode.scalar?.string ?? entry.span.inlineValue)
                    : lines[entry.lines.dropFirst()].joined(separator: lineEnding)
                fields.append(FrontmatterField(
                    key: entry.key,
                    value: fieldValue(entry.key, parsed, entry.valueNode, raw),
                    rawValue: raw
                ))
            }
            for key in rem.sorted() {
                fields.append(FrontmatterField(
                    key: key,
                    value: fieldValue(key, parsed, parsed.root?[key], nil),
                    rawValue: nil
                ))
            }
            return FrontmatterParseResult(block: FrontmatterBlock(
                rawYAML: rawYAML,
                fields: fields,
                lineEnding: lineEnding
            ))
        } catch {
            return FrontmatterParseResult(
                block: FrontmatterBlock(rawYAML: rawYAML, fields: [], lineEnding: lineEnding),
                error: FrontmatterError(message: String(describing: error))
            )
        }
    }

    private static func fieldValue(_ key: String, _ parsed: ParsedMapping, _ node: Node?,
                                   _ raw: String?) -> FrontmatterValue
    {
        if let flag = parsed.values[key] as? Bool { return .bool(flag) }
        if let list = parsed
            .values[key] as? [Any] { return scalarStrings(list).map(FrontmatterValue.stringList) ?? .raw(raw ?? "") }
        let scalar = node?.scalar ?? parsed.root?[key]?.scalar
        if key == "date" { return scalar.map { .date($0.string) } ?? .raw(raw ?? "") }
        if key == "tags" {
            return scalar.map {
                .stringList($0.string.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                    .split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty })
            } ?? .raw(raw ?? "")
        }
        if key == "draft", let scalar, scalar.style == .plain, ["true", "false"].contains(scalar.string.lowercased()) {
            return .bool(scalar.string.lowercased() == "true")
        }
        return (parsed.values[key] as? String).map(FrontmatterValue.string) ?? .raw(raw ?? "")
    }

    private static func scalarStrings(_ values: [Any]) -> [String]? {
        var out: [String] = []
        for val in values {
            switch val {
            case let str as String: out.append(str)
            case let flag as Bool: out.append(flag ? "true" : "false")
            case let num as Int: out.append(String(num))
            case let num as Double: out.append(String(num))
            case let num as Float: out.append(String(num))
            default: return nil
            }
        }
        return out
    }
}
