import Foundation

public enum MDXImportParser {
    public static func componentNames(in text: String) -> [String] {
        CompletionDocument(text: text, headings: false, imports: true).componentNames
    }

    /// The line needs the whole shape `import <bindings> from "module"`; otherwise it
    /// suggests nothing. Within that shape, only a binding that cannot be a component is skipped.
    static func names(on line: Substring) -> [String] {
        var tokens = ImportTokens(rest: line)
        guard tokens.next() == "import" else { return [] }
        var bindings: [[Substring]] = []
        var token = tokens.next()
        if let name = token, name != "{", name != "*" {
            bindings.append([name])
            token = tokens.next()
            // `type` names a default binding only before "," or "from". Before
            // anything else it makes the import type-only.
            if token == "," {
                token = tokens.next()
                guard token == "{" || token == "*" else { return [] }
            } else if token != "from" {
                return []
            }
        }
        if token == "*" {
            bindings.append(["*", tokens.next() ?? "", tokens.next() ?? ""])
            token = tokens.next()
        } else if token == "{" {
            bindings += tokens.bindingsBeforeClosingBrace()
            token = tokens.next()
        }
        guard token == "from", let module = tokens.next(), isString(module) else { return [] }
        return bindings.compactMap(componentName)
    }

    private static func componentName(in binding: [Substring]) -> String? {
        guard binding.count == 1 || (binding.count == 3 && binding[1] == "as" && isExport(binding[0])),
              let name = binding.last, let first = name.unicodeScalars.first,
              CharacterSet.uppercaseLetters.contains(first), isIdentifier(name) else { return nil }
        return String(name)
    }

    private static func isExport(_ name: Substring) -> Bool {
        name == "*" || isString(name) || isIdentifier(name)
    }

    private static func isString(_ token: Substring) -> Bool {
        token.first == "'" || token.first == "\""
    }

    private static func isIdentifier(_ name: Substring) -> Bool {
        guard let first = name.unicodeScalars.first,
              first.properties.isIDStart || first == "_" || first == "$" else { return false }
        return name.unicodeScalars.dropFirst().allSatisfy {
            $0.properties.isIDContinue || $0 == "$" || $0 == "\u{200C}" || $0 == "\u{200D}"
        }
    }
}

/// Splits an import line into words, quoted strings and the punctuation `{ } , *`.
/// After an unterminated string there are no more tokens.
private struct ImportTokens {
    private var rest: Substring

    init(rest: Substring) {
        self.rest = rest
    }

    mutating func next() -> Substring? {
        rest = rest.drop(while: \.isWhitespace)
        guard let first = rest.first else { return nil }
        let end: Substring.Index
        if first == "'" || first == "\"" {
            guard let close = closingQuote(first) else {
                rest = rest[rest.endIndex...]
                return nil
            }
            end = rest.index(after: close)
        } else if "{},*".contains(first) {
            end = rest.index(after: rest.startIndex)
        } else {
            end = rest.firstIndex { $0.isWhitespace || "{},*'\"".contains($0) } ?? rest.endIndex
        }
        defer { rest = rest[end...] }
        return rest[..<end]
    }

    /// The comma-separated bindings of a named group whose `{` was just read. A group
    /// that never closes, or opens another, leaves no more tokens.
    mutating func bindingsBeforeClosingBrace() -> [[Substring]] {
        var bindings: [[Substring]] = [[]]
        while let token = next(), token != "}" {
            switch token {
            case "{": rest = rest[rest.endIndex...]
            case ",": bindings.append([])
            default: bindings[bindings.count - 1].append(token)
            }
        }
        return bindings
    }

    private func closingQuote(_ quote: Character) -> Substring.Index? {
        var escaped = false
        return rest.indices.dropFirst().first { index in
            let character = rest[index]
            if !escaped, character == quote { return true }
            escaped = !escaped && character == "\\"
            return false
        }
    }
}
