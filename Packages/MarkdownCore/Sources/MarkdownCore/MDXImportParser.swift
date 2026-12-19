import Foundation

public enum MDXImportParser {
    public static func componentNames(in text: String) -> [String] {
        CompletionDocument(text: text, headings: false, imports: true).componentNames
    }

    static func names(on line: Substring) -> [String] {
        guard line.hasPrefix("import") else { return [] }
        let words = line.split(whereSeparator: \.isWhitespace)
        guard words.first == "import", words.count >= 3, words[1] != "type" else { return [] }
        let separator = words.indices.dropFirst().dropLast().first { index in
            let module = words[index + 1]
            return (words[index] == "from" || words[index].hasSuffix("}from"))
                && (module.first == "'" || module.first == "\"")
        }
        guard let separator else { return [] }
        let clause = line[words[1].startIndex ..< words[separator].endIndex].dropLast("from".count)
        let brace = clause.firstIndex(of: "{") ?? clause.endIndex
        var bindings = clause[..<brace].split(separator: ",")
        if let close = clause[brace...].firstIndex(of: "}") {
            bindings += clause[clause.index(after: brace) ..< close].split(separator: ",")
        }
        return bindings.compactMap { binding in
            let tokens = binding.split(whereSeparator: \.isWhitespace)
            guard tokens.count == 1 || (tokens.count == 3 && tokens[1] == "as"),
                  let name = tokens.last, let first = name.unicodeScalars.first,
                  CharacterSet.uppercaseLetters.contains(first),
                  name.unicodeScalars.allSatisfy({ $0.properties.isIDContinue || $0 == "$" }) else { return nil }
            return String(name)
        }
    }
}
