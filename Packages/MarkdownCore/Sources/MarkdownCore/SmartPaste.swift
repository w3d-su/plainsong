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
        if lowercasedScheme == "http" || lowercasedScheme == "https" {
            return url.host?.isEmpty == false
        }
        // Any `word:rest` text parses with a scheme: `localhost:3000`, `Foo::bar`,
        // `note:draft`. Count only `scheme://` links, such as `ftp://`, `file:///` and app
        // links, and the opaque schemes people link in prose.
        return candidate.dropFirst(scheme.count).hasPrefix("://")
            || opaqueLinkSchemes.contains(lowercasedScheme)
    }

    private static let opaqueLinkSchemes: Set<String> = ["mailto", "tel"]

    public static func linkReplacement(selection: String, url: String) -> String? {
        guard !selection.isEmpty, isSingleURL(url) else { return nil }
        return "[\(selection)](\(url))"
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
