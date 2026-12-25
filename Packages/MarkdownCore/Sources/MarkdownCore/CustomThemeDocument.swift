import Foundation

/// A schema v1 color theme. Missing slots inherit the built-in palette; `nil` dark
/// inherits the built-in dark palette for every slot. Values are `#RRGGBB` or
/// `#RRGGBBAA` and never CSS text.
public struct CustomThemeDocument: Equatable, Sendable {
    public static let schemaVersion = 1
    public static let maximumByteCount = 64 * 1024
    public static let builtInIdentifiers: Set<String> = [
        "standard", "graphite", "glacier-glass", "dusk-glass", "frosted-glass",
    ]
    /// NFC-normalized name, in Unicode scalars.
    public static let maximumNameScalarCount = 128

    /// Closed editor slots. `gutter` is the gutter track; omitted, it follows the editor background.
    public static let editorColorKeys = [
        "text", "muted", "heading", "link", "code", "codeBackground", "frontmatter",
        "frontmatterBackground", "listMarker", "tsxKeyword", "tsxString", "tsxTag",
        "tsxAttribute", "tsxPunctuation", "background", "selection", "caret", "gutter",
    ]

    /// Closed preview slots. Names match the bundled custom properties without the `--preview-` / `--` prefix.
    public static let previewColorKeys = [
        "fg", "bg", "muted", "accent", "border", "separator", "stripe", "code-bg",
        "caution-bg", "caution-border", "caution-fg", "hl-keyword", "hl-string",
        "hl-number", "hl-comment", "hl-function", "hl-type", "hl-attribute",
        "hl-declaration", "hl-preprocessor", "hl-link", "hl-addition-bg", "hl-deletion-bg",
    ]

    public var id: String
    public var name: String
    public var light: CustomThemePalette
    public var dark: CustomThemePalette?

    public init(id: String, name: String, light: CustomThemePalette, dark: CustomThemePalette? = nil) {
        self.id = id
        self.name = name
        self.light = light
        self.dark = dark
    }
}

public struct CustomThemePalette: Equatable, Sendable {
    public var editor: [String: String]
    public var preview: [String: String]

    public init(editor: [String: String] = [:], preview: [String: String] = [:]) {
        self.editor = editor
        self.preview = preview
    }
}

public enum CustomThemeValidationFailure: Equatable, Sendable, Error {
    case exceedsMaximumSize(byteCount: Int)
    case invalidUTF8
    case invalidJSON
    case unknownField(String)
    case missingField(String)
    case unsupportedSchemaVersion(Int)
    case identifier
    case reservedIdentifier(String)
    case name
    case color(String)
    case nonOpaqueColor(String)
}

public enum CustomThemeValidation {
    private static let rootKeys: Set<String> = ["schemaVersion", "id", "name", "light", "dark"]
    private static let paletteKeys: Set<String> = ["editor", "preview"]
    private static let editorKeySet = Set(CustomThemeDocument.editorColorKeys)
    private static let previewKeySet = Set(CustomThemeDocument.previewColorKeys)
    private static let opaqueEditorKeys: Set<String> = ["text", "caret", "background"]

    public static func validate(
        _ data: Data,
        reservedIdentifiers: Set<String> = CustomThemeDocument.builtInIdentifiers
    ) -> Result<CustomThemeDocument, CustomThemeValidationFailure> {
        do {
            return try .success(parseDocument(data, reservedIdentifiers: reservedIdentifiers))
        } catch {
            return .failure(error)
        }
    }

    public static func isIdentifier(_ value: String) -> Bool {
        let scalars = value.unicodeScalars
        guard (1 ... 64).contains(scalars.count) else { return false }
        return scalars.allSatisfy { ("a" ... "z").contains($0) || ("0" ... "9").contains($0) || $0 == "-" }
    }

    public static func isHexColor(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 7 || bytes.count == 9, bytes[0] == 0x23 else { return false }
        return bytes.dropFirst().allSatisfy {
            ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x46) || ($0 >= 0x61 && $0 <= 0x66)
        }
    }

    private static func parseDocument(
        _ data: Data,
        reservedIdentifiers: Set<String>
    ) throws(CustomThemeValidationFailure) -> CustomThemeDocument {
        if data.count > CustomThemeDocument.maximumByteCount {
            throw .exceedsMaximumSize(byteCount: data.count)
        }
        guard let text = String(bytes: data, encoding: .utf8) else { throw .invalidUTF8 }
        guard let root = StrictJSONParser.parseObject(text) else { throw .invalidJSON }
        if let unknown = unknownField(in: root, allowed: rootKeys, path: "") { throw .unknownField(unknown) }
        try validateSchemaVersion(in: root)
        let id = try validatedIdentifier(in: root, reservedIdentifiers: reservedIdentifiers)
        guard let name = try normalizedName(requiredString("name", in: root)) else { throw .name }
        guard let lightValue = root["light"] else { throw .missingField("light") }
        let light = try parsePalette(lightValue, path: "light")
        let dark = try root["dark"].map { value throws(CustomThemeValidationFailure) in
            try parsePalette(value, path: "dark")
        }
        return CustomThemeDocument(id: id, name: name, light: light, dark: dark)
    }

    private static func validateSchemaVersion(
        in root: [String: StrictJSONValue]
    ) throws(CustomThemeValidationFailure) {
        guard let schemaValue = root["schemaVersion"] else { throw .missingField("schemaVersion") }
        guard case let .integer(version) = schemaValue else { throw .invalidJSON }
        guard version == CustomThemeDocument.schemaVersion else { throw .unsupportedSchemaVersion(version) }
    }

    private static func validatedIdentifier(
        in root: [String: StrictJSONValue], reservedIdentifiers: Set<String>
    ) throws(CustomThemeValidationFailure) -> String {
        let id = try requiredString("id", in: root)
        guard isIdentifier(id) else { throw .identifier }
        guard !reservedIdentifiers.contains(id) else { throw .reservedIdentifier(id) }
        return id
    }

    private static func requiredString(
        _ key: String, in object: [String: StrictJSONValue]
    ) throws(CustomThemeValidationFailure) -> String {
        guard let value = object[key] else { throw .missingField(key) }
        guard case let .string(text) = value else { throw .invalidJSON }
        return text
    }

    private static func parsePalette(
        _ value: StrictJSONValue, path: String
    ) throws(CustomThemeValidationFailure) -> CustomThemePalette {
        guard case let .object(object) = value else { throw .invalidJSON }
        if let unknown = unknownField(in: object, allowed: paletteKeys, path: path) { throw .unknownField(unknown) }
        let editor = try parseColors(
            object["editor"], path: "\(path).editor", allowed: editorKeySet, opaqueKeys: opaqueEditorKeys
        )
        let preview = try parseColors(
            object["preview"], path: "\(path).preview", allowed: previewKeySet, opaqueKeys: []
        )
        return CustomThemePalette(editor: editor, preview: preview)
    }

    private static func parseColors(
        _ value: StrictJSONValue?, path: String, allowed: Set<String>, opaqueKeys: Set<String>
    ) throws(CustomThemeValidationFailure) -> [String: String] {
        guard let value else { return [:] }
        guard case let .object(object) = value else { throw .invalidJSON }
        if let unknown = unknownField(in: object, allowed: allowed, path: path) { throw .unknownField(unknown) }
        var colors: [String: String] = [:]
        for key in allowed.sorted() {
            guard let raw = object[key] else { continue }
            guard case let .string(text) = raw, isHexColor(text) else { throw .color("\(path).\(key)") }
            if opaqueKeys.contains(key), !isOpaqueHexColor(text) { throw .nonOpaqueColor("\(path).\(key)") }
            colors[key] = text
        }
        return colors
    }

    private static func normalizedName(_ name: String) -> String? {
        let normalized = name.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        let scalars = normalized.unicodeScalars
        guard !normalized.isEmpty, scalars.count <= CustomThemeDocument.maximumNameScalarCount else { return nil }
        guard scalars.contains(where: {
            !$0.properties.isDefaultIgnorableCodePoint && !$0.properties.isWhitespace && $0.value != 0x2800
        }) else { return nil }
        let hasHidden = scalars.contains {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: true
            default: false
            }
        }
        if hasHidden { return nil }
        if let first = scalars.first,
           [.nonspacingMark, .spacingMark, .enclosingMark].contains(first.properties.generalCategory)
        {
            return nil
        }
        return normalized
    }

    private static func isOpaqueHexColor(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        if bytes.count == 7 { return true }
        guard bytes.count == 9 else { return false }
        return (bytes[7] | 0x20) == 0x66 && (bytes[8] | 0x20) == 0x66
    }

    private static func unknownField(
        in object: [String: StrictJSONValue], allowed: Set<String>, path: String
    ) -> String? {
        guard let key = object.keys.filter({ !allowed.contains($0) }).sorted().first else { return nil }
        return path.isEmpty ? key : "\(path).\(key)"
    }
}

private enum StrictJSONValue {
    case object([String: Self])
    case array([Self])
    case string(String)
    case integer(Int)
    case other
}

/// Single-pass strict RFC 8259 parser enforcing nesting depth <= 32, unique object keys,
/// and exact integer syntax (rejecting floats like `1.0` / `1.00000000000000001` and Int overflow).
private struct StrictJSONParser {
    private static let maximumDepth = 32
    private let scalars: [Unicode.Scalar]
    private var index = 0

    static func parseObject(_ text: String) -> [String: StrictJSONValue]? {
        var parser = Self(scalars: Array(text.unicodeScalars))
        parser.skipWhitespace()
        guard case let .object(root)? = parser.parseValue(depth: 0) else { return nil }
        parser.skipWhitespace()
        return parser.index == parser.scalars.count ? root : nil
    }

    private mutating func parseValue(depth: Int) -> StrictJSONValue? {
        skipWhitespace()
        guard let scalar = peek() else { return nil }
        switch scalar {
        case "{": return parseObjectValue(depth: depth + 1)
        case "[": return parseArrayValue(depth: depth + 1)
        case "\"": return parseString().map(StrictJSONValue.string)
        case "t": return consumeLiteral("true") ? .other : nil
        case "f": return consumeLiteral("false") ? .other : nil
        case "n": return consumeLiteral("null") ? .other : nil
        case "-", "0" ... "9": return parseNumber()
        default: return nil
        }
    }

    private mutating func parseObjectValue(depth: Int) -> StrictJSONValue? {
        guard depth <= Self.maximumDepth, consume("{") else { return nil }
        skipWhitespace()
        if consume("}") { return .object([:]) }
        var dict: [String: StrictJSONValue] = [:]
        while true {
            guard let key = parseString(), dict[key] == nil else { return nil }
            skipWhitespace()
            guard consume(":"), let value = parseValue(depth: depth) else { return nil }
            dict[key] = value
            skipWhitespace()
            if consume("}") { return .object(dict) }
            guard consume(",") else { return nil }
            skipWhitespace()
        }
    }

    private mutating func parseArrayValue(depth: Int) -> StrictJSONValue? {
        guard depth <= Self.maximumDepth, consume("[") else { return nil }
        skipWhitespace()
        if consume("]") { return .array([]) }
        var items: [StrictJSONValue] = []
        while true {
            guard let value = parseValue(depth: depth) else { return nil }
            items.append(value)
            skipWhitespace()
            if consume("]") { return .array(items) }
            guard consume(",") else { return nil }
            skipWhitespace()
        }
    }

    private mutating func parseString() -> String? {
        guard consume("\"") else { return nil }
        var decoded = String.UnicodeScalarView()
        while let scalar = peek() {
            index += 1
            if scalar == "\"" { return String(decoded) }
            if scalar == "\\" {
                guard let escaped = parseEscape() else { return nil }
                decoded.append(escaped)
                continue
            }
            if scalar.value < 0x20 { return nil }
            decoded.append(scalar)
        }
        return nil
    }

    private static let escapeMap: [Unicode.Scalar: Unicode.Scalar] = [
        "\"": "\"", "\\": "\\", "/": "/", "b": "\u{08}", "f": "\u{0C}", "n": "\n", "r": "\r", "t": "\t",
    ]

    private mutating func parseEscape() -> Unicode.Scalar? {
        guard let scalar = peek() else { return nil }
        index += 1
        if scalar == "u" { return parseUnicodeEscape() }
        return Self.escapeMap[scalar]
    }

    private mutating func parseUnicodeEscape() -> Unicode.Scalar? {
        guard let unit = parseHexUnit() else { return nil }
        if (0xD800 ... 0xDBFF).contains(unit) {
            guard consume("\\"), consume("u"), let low = parseHexUnit(), (0xDC00 ... 0xDFFF).contains(low) else {
                return nil
            }
            return Unicode.Scalar(0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00))
        }
        guard !(0xDC00 ... 0xDFFF).contains(unit) else { return nil }
        return Unicode.Scalar(unit)
    }

    private mutating func parseHexUnit() -> UInt32? {
        var unit: UInt32 = 0
        for _ in 0 ..< 4 {
            guard let scalar = peek(), let digit = hexDigit(scalar.value) else { return nil }
            index += 1
            unit = (unit << 4) | digit
        }
        return unit
    }

    private mutating func parseNumber() -> StrictJSONValue? {
        let start = index
        if peek() == "-" { index += 1 }
        guard let first = peek(), ("0" ... "9").contains(first) else { return nil }
        index += 1
        if first != "0" { skipDigits() }
        var isExactInteger = true
        if peek() == "." {
            isExactInteger = false
            index += 1
            guard skipAtLeastOneDigit() else { return nil }
        }
        if peek() == "e" || peek() == "E" {
            isExactInteger = false
            index += 1
            if peek() == "+" || peek() == "-" { index += 1 }
            guard skipAtLeastOneDigit() else { return nil }
        }
        guard isExactInteger, let value = Int(String(String.UnicodeScalarView(scalars[start ..< index]))) else {
            return .other
        }
        return .integer(value)
    }

    private mutating func skipDigits() {
        while let scalar = peek(), ("0" ... "9").contains(scalar) {
            index += 1
        }
    }

    private mutating func skipAtLeastOneDigit() -> Bool {
        guard let scalar = peek(), ("0" ... "9").contains(scalar) else { return false }
        index += 1
        skipDigits()
        return true
    }

    private mutating func consumeLiteral(_ literal: String) -> Bool {
        for scalar in literal.unicodeScalars {
            guard consume(scalar) else { return false }
        }
        return true
    }

    private mutating func skipWhitespace() {
        while let scalar = peek(), scalar == " " || scalar == "\n" || scalar == "\r" || scalar == "\t" {
            index += 1
        }
    }

    private func peek() -> Unicode.Scalar? {
        index < scalars.count ? scalars[index] : nil
    }

    private mutating func consume(_ expected: Unicode.Scalar) -> Bool {
        guard peek() == expected else { return false }
        index += 1
        return true
    }

    private func hexDigit(_ value: UInt32) -> UInt32? {
        switch value {
        case 0x30 ... 0x39: value - 0x30
        case 0x41 ... 0x46: value - 0x41 + 10
        case 0x61 ... 0x66: value - 0x61 + 10
        default: nil
        }
    }
}
