import Foundation

public enum SmartPaste {
    public static func isSingleURL(_ candidate: String) -> Bool {
        guard !candidate.isEmpty,
              candidate.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !candidate.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }),
              let url = URL(string: candidate),
              let scheme = url.scheme,
              !scheme.isEmpty
        else {
            return false
        }

        let lowercasedScheme = scheme.lowercased()
        guard !disallowedSchemes.contains(lowercasedScheme) else { return false }
        if lowercasedScheme == "http" || lowercasedScheme == "https" {
            return url.host?.isEmpty == false
        }
        // Any `word:rest` text parses with a scheme: `localhost:3000`, `Foo::bar`,
        // `note:draft`. Require content after `://` or an explicitly supported opaque scheme.
        let payload = candidate.dropFirst(scheme.count + 1)
        if payload.hasPrefix("//") {
            return !payload.dropFirst(2).isEmpty
        }
        return !payload.isEmpty && opaqueLinkSchemes.contains(lowercasedScheme)
    }

    private static let disallowedSchemes: Set<String> = ["javascript", "vbscript", "data"]
    private static let opaqueLinkSchemes: Set<String> = ["mailto", "tel"]

    public static func linkReplacement(selection: String, url: String) -> String? {
        guard !selection.isEmpty, isSingleURL(url) else { return nil }
        return "[\(selection)](\(markdownDestination(url)))"
    }

    public static func imageInsertion(relativePath: String) -> String {
        "![](\(markdownDestination(relativePath)))"
    }

    /// A pasted query or fragment is already valid in a bare Markdown destination.
    /// Quote delimiters that would end the link, and escape punctuation inside
    /// the angle brackets, including a final backslash before the closing bracket.
    static func markdownDestination(_ destination: String) -> String {
        let sanitized = destination
            .replacingOccurrences(of: "\r", with: "%0D")
            .replacingOccurrences(of: "\n", with: "%0A")
        guard sanitized.rangeOfCharacter(from: destinationDelimiters) != nil else { return sanitized }
        var result = "<"
        result.reserveCapacity(sanitized.utf8.count + 2)
        for scalar in sanitized.unicodeScalars {
            if scalar == "\\" || scalar == "<" || scalar == ">" { result.append("\\") }
            result.unicodeScalars.append(scalar)
        }
        result.append(">")
        return result
    }

    private static let destinationDelimiters = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "()<>\\"))
}
