import Foundation

/// A schema v1 color theme (`#RRGGBB` or `#RRGGBBAA` only).
public struct CustomThemeDocument: Equatable, Sendable {
    public static let schemaVersion = 1, maximumByteCount = 64 * 1024, maximumNameScalarCount = 128
    public static let builtInIdentifiers: Set<String> = [
        "standard",
        "graphite",
        "glacier-glass",
        "dusk-glass",
        "frosted-glass",
    ]
    /// Closed editor slots. `gutter` is the gutter track; omitted, it follows the editor background.
    public static let editorColorKeys = [
        "text", "muted", "heading", "link", "code", "codeBackground", "frontmatter", "frontmatterBackground",
        "listMarker", "tsxKeyword", "tsxString", "tsxTag", "tsxAttribute", "tsxPunctuation", "background", "selection",
        "caret", "gutter",
    ]
    /// Closed preview slots. Names match the bundled custom properties without the `--preview-` / `--` prefix.
    /// Preview tokens are validated with the file and are not applied until a later bridge change.
    public static let previewColorKeys = [
        "fg", "bg", "muted", "accent", "border", "separator", "stripe", "code-bg", "caution-bg", "caution-border",
        "caution-fg", "hl-keyword", "hl-string", "hl-number", "hl-comment", "hl-function", "hl-type", "hl-attribute",
        "hl-declaration", "hl-preprocessor", "hl-link", "hl-addition-bg", "hl-deletion-bg",
    ]

    public var id: String, name: String, light: CustomThemePalette, dark: CustomThemePalette?
    public init(id: String, name: String, light: CustomThemePalette, dark: CustomThemePalette? = nil) {
        self.id = id
        self.name = name
        self.light = light
        self.dark = dark
    }
}

public struct CustomThemePalette: Equatable, Sendable {
    public var editor: [String: String], preview: [String: String]
    public init(editor: [String: String] = [:], preview: [String: String] = [:]) {
        self.editor = editor
        self.preview = preview
    }
}

public enum CustomThemeValidationFailure: Equatable, Sendable, Error {
    case exceedsMaximumSize(byteCount: Int), invalidUTF8, invalidJSON, unknownField(String), missingField(String)
    case unsupportedSchemaVersion(Int), identifier, reservedIdentifier(String), name, color(String),
         nonOpaqueColor(String)
}

public enum CustomThemeValidation {
    private static let rootKeys: Set<String> = ["schemaVersion", "id", "name", "light", "dark"]
    private static let paletteKeys: Set<String> = ["editor", "preview"]
    private static let editorKeySet = Set(CustomThemeDocument.editorColorKeys),
                       previewKeySet = Set(CustomThemeDocument.previewColorKeys)
    private static let opaqueEditorKeys: Set<String> = ["text", "caret", "background"]

    public static func validate(
        _ data: Data, reservedIdentifiers: Set<String> = CustomThemeDocument.builtInIdentifiers
    ) -> Result<CustomThemeDocument, CustomThemeValidationFailure> {
        do {
            return try .success(parseDocument(data, reservedIdentifiers: reservedIdentifiers))
        } catch {
            return .failure(error)
        }
    }

    public static func isIdentifier(_ value: String) -> Bool {
        let scalars = value.unicodeScalars
        return (1 ... 64).contains(scalars.count) && scalars.allSatisfy {
            ("a" ... "z").contains($0) || ("0" ... "9").contains($0) || $0 == "-"
        }
    }

    public static func isHexColor(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        return (bytes.count == 7 || bytes.count == 9) && bytes[0] == 0x23 && bytes.dropFirst()
            .allSatisfy { UInt32($0).hexDigitValue != nil }
    }

    private static func parseDocument(_ data: Data,
                                      reservedIdentifiers: Set<String>) throws(CustomThemeValidationFailure)
        -> CustomThemeDocument
    {
        if data.count > CustomThemeDocument.maximumByteCount { throw .exceedsMaximumSize(byteCount: data.count) }
        guard let text = String(bytes: data, encoding: .utf8) else { throw .invalidUTF8 }
        guard let root = StrictJSONParser.parseObject(text) else { throw .invalidJSON }
        if let unknown = unknownField(in: root, allowed: rootKeys, path: "") { throw .unknownField(unknown) }
        try validateVersion(in: root)
        let id = try requiredString("id", in: root)
        guard isIdentifier(id) else { throw .identifier }
        guard !reservedIdentifiers.contains(id) else { throw .reservedIdentifier(id) }
        guard let name = try normalizedName(requiredString("name", in: root)) else { throw .name }
        guard let lightVal = root["light"] else { throw .missingField("light") }
        let light = try parsePalette(lightVal, path: "light")
        let dark = try root["dark"]
            .map { val throws(CustomThemeValidationFailure) in try parsePalette(val, path: "dark") }
        return CustomThemeDocument(id: id, name: name, light: light, dark: dark)
    }

    private static func validateVersion(in root: [String: StrictJSONValue]) throws(CustomThemeValidationFailure) {
        guard let val = root["schemaVersion"] else { throw .missingField("schemaVersion") }
        guard case let .integer(ver) = val else { throw .invalidJSON }
        guard ver == CustomThemeDocument.schemaVersion else { throw .unsupportedSchemaVersion(ver) }
    }

    private static func requiredString(_ key: String,
                                       in obj: [String: StrictJSONValue]) throws(CustomThemeValidationFailure) -> String
    {
        guard let val = obj[key] else { throw .missingField(key) }
        guard case let .string(text) = val else { throw .invalidJSON }
        return text
    }

    private static func parsePalette(_ val: StrictJSONValue,
                                     path: String) throws(CustomThemeValidationFailure) -> CustomThemePalette
    {
        guard case let .object(obj) = val else { throw .invalidJSON }
        if let unknown = unknownField(in: obj, allowed: paletteKeys, path: path) { throw .unknownField(unknown) }
        return try CustomThemePalette(
            editor: parseColors(obj["editor"], path: "\(path).editor", allowed: editorKeySet, opaque: opaqueEditorKeys),
            preview: parseColors(obj["preview"], path: "\(path).preview", allowed: previewKeySet, opaque: [])
        )
    }

    private static func parseColors(
        _ val: StrictJSONValue?, path: String, allowed: Set<String>, opaque: Set<String>
    ) throws(CustomThemeValidationFailure) -> [String: String] {
        guard let val else { return [:] }
        guard case let .object(obj) = val else { throw .invalidJSON }
        if let unknown = unknownField(in: obj, allowed: allowed, path: path) { throw .unknownField(unknown) }
        var colors: [String: String] = [:]
        for key in allowed.sorted() {
            guard let raw = obj[key] else { continue }
            guard case let .string(text) = raw, isHexColor(text) else { throw .color("\(path).\(key)") }
            let bytes = Array(text.utf8)
            if opaque.contains(key), bytes.count == 9, (bytes[7] | 0x20) != 0x66 || (bytes[8] | 0x20) != 0x66 {
                throw .nonOpaqueColor("\(path).\(key)")
            }
            colors[key] = text
        }
        return colors
    }

    /// Stores the trimmed NFC form. Callers display that string, so leading spaces,
    /// line breaks, and a name made only of combining marks never reach the picker.
    private static func normalizedName(_ name: String) -> String? {
        let norm = name.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        let scalars = norm.unicodeScalars
        guard !norm.isEmpty, scalars.count <= CustomThemeDocument.maximumNameScalarCount,
              scalars
                  .contains(where: {
                      !$0.properties.isDefaultIgnorableCodePoint && !$0.properties.isWhitespace && $0.value != 0x2800
                  }),
              !scalars
                  .contains(where: {
                      [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
                  }),
              !scalars.first
                  .map({ [.nonspacingMark, .spacingMark, .enclosingMark].contains($0.properties.generalCategory) })!
        else { return nil }
        return norm
    }

    private static func unknownField(in obj: [String: StrictJSONValue], allowed: Set<String>, path: String) -> String? {
        obj.keys.filter { !allowed.contains($0) }.sorted().first.map { path.isEmpty ? $0 : "\(path).\($0)" }
    }
}

private enum StrictJSONValue { case object([String: Self]), array([Self]), string(String), integer(Int), other }

/// Single-pass strict RFC 8259 parser: depth <= 32, unique object keys, exact integer syntax. Like
/// `JSONSerialization`, which read the themes stored so far, it accepts a byte order mark and one
/// comma after the last member.
private struct StrictJSONParser {
    private static let escapeMap: [Unicode.Scalar: Unicode.Scalar] = [
        "\"": "\"", "\\": "\\", "/": "/", "b": "\u{08}", "f": "\u{0C}", "n": "\n", "r": "\r", "t": "\t",
    ]
    private let scalars: [Unicode.Scalar]
    private var idx = 0

    static func parseObject(_ text: String) -> [String: StrictJSONValue]? {
        var parser = Self(scalars: Array(text.unicodeScalars))
        _ = parser.consume("\u{FEFF}")
        parser.skipWS()
        guard case let .object(root)? = parser.parseValue(depth: 0) else { return nil }
        parser.skipWS()
        return parser.idx == parser.scalars.count ? root : nil
    }

    private mutating func parseValue(depth: Int) -> StrictJSONValue? {
        skipWS()
        guard idx < scalars.count else { return nil }
        switch scalars[idx] {
        case "{": return parseObjectValue(depth: depth + 1)
        case "[": return parseArrayValue(depth: depth + 1)
        case "\"": return parseString().map(StrictJSONValue.string)
        case "t": return "true".unicodeScalars.allSatisfy { consume($0) } ? .other : nil
        case "f": return "false".unicodeScalars.allSatisfy { consume($0) } ? .other : nil
        case "n": return "null".unicodeScalars.allSatisfy { consume($0) } ? .other : nil
        case "-", "0" ... "9": return parseNumber()
        default: return nil
        }
    }

    private mutating func parseObjectValue(depth: Int) -> StrictJSONValue? {
        guard depth <= 32, consume("{") else { return nil }
        skipWS()
        if consume("}") { return .object([:]) }
        var dict: [String: StrictJSONValue] = [:]
        while true {
            guard let key = parseString(), dict[key] == nil else { return nil }
            skipWS()
            guard consume(":"), let val = parseValue(depth: depth) else { return nil }
            dict[key] = val
            skipWS()
            let hasComma = consume(",")
            skipWS()
            if consume("}") { return .object(dict) }
            guard hasComma else { return nil }
        }
    }

    private mutating func parseArrayValue(depth: Int) -> StrictJSONValue? {
        guard depth <= 32, consume("[") else { return nil }
        skipWS()
        if consume("]") { return .array([]) }
        var items: [StrictJSONValue] = []
        while true {
            guard let val = parseValue(depth: depth) else { return nil }
            items.append(val)
            skipWS()
            let hasComma = consume(",")
            skipWS()
            if consume("]") { return .array(items) }
            guard hasComma else { return nil }
        }
    }

    private mutating func parseString() -> String? {
        guard consume("\"") else { return nil }
        var out = String.UnicodeScalarView()
        while idx < scalars.count {
            let scalar = scalars[idx]
            idx += 1
            if scalar == "\"" { return String(out) }
            if scalar == "\\" {
                guard idx < scalars.count else { return nil }
                let esc = scalars[idx]
                idx += 1
                guard let resolved = esc == "u" ? parseUnicodeEscape() : Self.escapeMap[esc] else { return nil }
                out.append(resolved)
                continue
            }
            if scalar.value < 0x20 { return nil }
            out.append(scalar)
        }
        return nil
    }

    private mutating func parseUnicodeEscape() -> Unicode.Scalar? {
        func hexUnit() -> UInt32? {
            var unit: UInt32 = 0
            for _ in 0 ..< 4 {
                guard idx < scalars.count, let digit = scalars[idx].value.hexDigitValue else { return nil }
                idx += 1
                unit = (unit << 4) | digit
            }
            return unit
        }
        guard let unit = hexUnit() else { return nil }
        if (0xD800 ... 0xDBFF).contains(unit) {
            guard consume("\\"), consume("u"), let low = hexUnit(),
                  (0xDC00 ... 0xDFFF).contains(low) else { return nil }
            return Unicode.Scalar(0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00))
        }
        return (0xDC00 ... 0xDFFF).contains(unit) ? nil : Unicode.Scalar(unit)
    }

    private mutating func parseNumber() -> StrictJSONValue? {
        let start = idx
        _ = consume("-")
        guard idx < scalars.count, ("0" ... "9").contains(scalars[idx]) else { return nil }
        let first = scalars[idx]
        idx += 1
        if first != "0" { _ = consumeDigits(requireOne: false) }
        var isExact = true
        if consume(".") {
            isExact = false
            guard consumeDigits(requireOne: true) else { return nil }
        }
        if consume("e") || consume("E") {
            isExact = false
            _ = consume("+") || consume("-")
            guard consumeDigits(requireOne: true) else { return nil }
        }
        guard isExact, let val = Int(String(String.UnicodeScalarView(scalars[start ..< idx]))) else { return .other }
        return .integer(val)
    }

    private mutating func consumeDigits(requireOne: Bool) -> Bool {
        let start = idx
        while idx < scalars.count, ("0" ... "9").contains(scalars[idx]) {
            idx += 1
        }
        return !requireOne || idx > start
    }

    private mutating func skipWS() {
        while idx < scalars.count, [" ", "\n", "\r", "\t"].contains(scalars[idx]) {
            idx += 1
        }
    }

    private mutating func consume(_ expected: Unicode.Scalar) -> Bool {
        guard idx < scalars.count, scalars[idx] == expected else { return false }
        idx += 1
        return true
    }
}
