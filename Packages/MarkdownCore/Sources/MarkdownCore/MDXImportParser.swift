import Foundation

public enum MDXImportParser {
    public static func componentNames(in text: String) -> [String] {
        CompletionDocument(text: text, headings: false, imports: true).componentNames
    }

    static func names(on line: Substring) -> [String] {
        guard line.hasPrefix("import"), line.dropFirst(6).first?.isWhitespace == true,
              let clause = importClause(in: line.dropFirst(6).drop(while: \.isWhitespace)),
              clause.prefix(while: { !$0.isWhitespace && $0 != "{" }) != "type" else { return [] }
        let brace = clause.firstIndex(of: "{") ?? clause.endIndex
        var bindings = clause[..<brace].split(separator: ",")
        if let close = clause[brace...].firstIndex(of: "}") {
            bindings += clause[clause.index(after: brace) ..< close].split(separator: ",")
        }
        return bindings.compactMap { binding in
            let tokens = binding.split(whereSeparator: \.isWhitespace)
            guard tokens.count == 1 || (tokens.count == 3 && tokens[1] == "as" && isExport(tokens[0])),
                  let name = tokens.last, let first = name.unicodeScalars.first,
                  CharacterSet.uppercaseLetters.contains(first), isIdentifier(name) else { return nil }
            return String(name)
        }
    }

    /// A closing brace and the module quote can both touch "from". An exported
    /// name such as { from as Source } does not introduce the module string.
    private static func importClause(in body: Substring) -> Substring? {
        for start in body.indices where body[start] == "f" {
            let clause = body[..<start]
            guard clause.last == "}" || clause.last?.isWhitespace == true,
                  body[start...].hasPrefix("from") else { continue }
            let module = body[start...].dropFirst(4).drop(while: \.isWhitespace)
            guard let quote = module.first, quote == "'" || quote == "\"" else { continue }
            var escaped = false
            for character in module.dropFirst() {
                if !escaped, character == quote { return clause }
                escaped = !escaped && character == "\\"
            }
            return nil
        }
        return nil
    }

    private static func isExport(_ name: Substring) -> Bool {
        if name == "*" { return true }
        if let quote = name.first, quote == "'" || quote == "\"" {
            return name.count > 1 && name.last == quote
        }
        return isIdentifier(name)
    }

    private static func isIdentifier(_ name: Substring) -> Bool {
        guard let first = name.unicodeScalars.first,
              first.properties.isIDStart || first == "_" || first == "$" else { return false }
        return name.unicodeScalars.dropFirst().allSatisfy {
            $0.properties.isIDContinue || $0 == "$" || $0 == "\u{200C}" || $0 == "\u{200D}"
        }
    }
}
