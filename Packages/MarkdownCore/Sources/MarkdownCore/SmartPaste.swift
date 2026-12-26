import Foundation

public enum SmartPaste {
    public static func isSingleURL(_ candidate: String) -> Bool {
        guard !candidate.isEmpty,
              candidate.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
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

    static func markdownDestination(_ relativePath: String) -> String {
        guard relativePath.rangeOfCharacter(from: markdownDestinationDelimiterCharacters) != nil else {
            return relativePath
        }

        let escapedPath = relativePath.replacingOccurrences(of: ">", with: "\\>")
        return "<\(escapedPath)>"
    }

    private static let markdownDestinationDelimiterCharacters = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "()<>#?"))
}
