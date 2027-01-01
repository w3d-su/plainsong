import Foundation

public enum MDXImportParser {
    public static func componentNames(in text: String) -> [String] {
        CompletionDocument(text: text, headings: false, imports: true).componentNames
    }

    /// Validate the entire import clause before suggesting any of its local names. Returns `nil` when
    /// the text ends inside a statement that is valid so far, which the next line may continue.
    static func names(in statement: Substring) -> [String]? {
        var tokens = ImportTokens(rest: statement)
        guard tokens.next() == "import" else { return [] }
        guard let locals = bindingsBeforeFrom(in: &tokens), let module = tokens.next(), isString(module)
        else { return tokens.ranOut ? nil : [] }
        return locals.compactMap { name in
            guard let first = name.unicodeScalars.first,
                  CharacterSet.uppercaseLetters.contains(first) else { return nil }
            return String(name)
        }
    }

    static func startsImport(_ line: Substring) -> Bool {
        var tokens = ImportTokens(rest: line)
        return tokens.next() == "import"
    }

    private static func bindingsBeforeFrom(in tokens: inout ImportTokens) -> [Substring]? {
        var locals: [Substring] = []
        guard var token = tokens.next() else { return nil }
        if token != "{", token != "*" {
            guard isIdentifier(token) else { return nil }
            locals.append(token)
            // Without a comma only `from` may follow the default binding.
            let separator = tokens.next()
            if separator == "from" { return locals }
            guard separator == ",", let group = tokens.next() else { return nil }
            token = group
        }
        switch token {
        case "*":
            guard tokens.next() == "as", let name = tokens.next(), isIdentifier(name) else { return nil }
            locals.append(name)
        case "{":
            guard readNamedBindings(from: &tokens, into: &locals) else { return nil }
        default:
            return nil
        }
        return tokens.next() == "from" ? locals : nil
    }

    /// An empty group and a single trailing comma are both legal.
    private static func readNamedBindings(from tokens: inout ImportTokens, into locals: inout [Substring]) -> Bool {
        var binding: [Substring] = []
        while let token = tokens.next() {
            if token == "}", binding.isEmpty { return true }
            if token == "," || token == "}" {
                guard appendBinding(binding, to: &locals) else { return false }
                if token == "}" { return true }
                binding.removeAll(keepingCapacity: true)
            } else {
                guard binding.count < 4 else { return false }
                binding.append(token)
            }
        }
        return false
    }

    private static func appendBinding(_ binding: [Substring], to locals: inout [Substring]) -> Bool {
        // `type as Label` imports a value. `type Foo` and `type Foo as Bar` import only types.
        let typeOnly = binding.first == "type" && (binding.count == 2 || binding.count == 4)
        let parts = binding.dropFirst(typeOnly ? 1 : 0)
        guard let local = parts.last, isIdentifier(local) else { return false }
        if parts.count != 1 {
            guard parts.count == 3, parts[parts.startIndex + 1] == "as",
                  let exported = parts.first, isString(exported) || isIdentifier(exported) else { return false }
        }
        if !typeOnly { locals.append(local) }
        return true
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
    /// Whether a token was asked for after the last one, rather than after an unterminated string.
    private(set) var ranOut = false
    private var isBroken = false

    init(rest: Substring) {
        self.rest = rest
    }

    mutating func next() -> Substring? {
        rest = rest.drop(while: \.isWhitespace)
        guard let first = rest.first else {
            ranOut = !isBroken
            return nil
        }
        let end: Substring.Index
        if first == "'" || first == "\"" {
            guard let close = closingQuote(first) else {
                rest = rest[rest.endIndex...]
                isBroken = true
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
