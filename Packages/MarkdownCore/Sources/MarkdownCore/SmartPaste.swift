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
        "![](\(markdownDestination(percentEncodedImagePath(relativePath))))"
    }

    /// A file name is literal text, but readers percent-decode an image destination once
    /// (`MarkdownImageSourcePath`). Encoding `%` along with line breaks keeps a name that
    /// contains `%0A` apart from one that contains a line feed. An encoded backslash needs no
    /// angle brackets, which the editor's image region refuses. An `&` that would start a
    /// character reference is encoded too, because the thumbnail loader does not read `\&`.
    /// A pasted URL is already encoded and must not come through here.
    private static func percentEncodedImagePath(_ path: String) -> String {
        var result = ""
        result.reserveCapacity(path.utf8.count)
        // Scalars, not characters: CR LF and a delimiter with a combining mark are one character.
        for scalar in path.unicodeScalars {
            switch scalar {
            case "%": result.append("%25")
            case "\\": result.append("%5C")
            case "\r": result.append("%0D")
            case "\n": result.append("%0A")
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result.replacingOccurrences(
            of: characterReferenceAmpersand,
            with: "%26",
            options: .regularExpression
        )
    }

    /// A pasted query or fragment is already valid in a bare Markdown destination.
    /// Quote delimiters that would end the link, and escape punctuation inside
    /// the angle brackets, including a final backslash before the closing bracket.
    /// Neither caller passes a line break: a URL with one is refused, an image path encodes it.
    static func markdownDestination(_ destination: String) -> String {
        guard destination.rangeOfCharacter(from: destinationDelimiters) != nil else {
            return escapingCharacterReferences(destination)
        }
        var result = "<"
        result.reserveCapacity(destination.utf8.count + 2)
        for scalar in destination.unicodeScalars {
            if scalar == "\\" || scalar == "<" || scalar == ">" { result.append("\\") }
            result.unicodeScalars.append(scalar)
        }
        result.append(">")
        return escapingCharacterReferences(result)
    }

    /// Markdown reads `&amp;` as `&` in both destination forms. `\&` keeps the text as pasted.
    /// The replacement is a template in which a backslash is special, so it is doubled: `\&`
    /// alone would write a plain `&`.
    private static func escapingCharacterReferences(_ destination: String) -> String {
        destination.replacingOccurrences(
            of: characterReferenceAmpersand,
            with: #"\\&"#,
            options: .regularExpression
        )
    }

    /// An `&` that can start a character reference, such as `&amp;` or `&#10;`. The semicolon is
    /// required, so `?a=1&copy=2` does not match. A name that Markdown does not know also matches,
    /// which changes nothing for the reader.
    private static let characterReferenceAmpersand = "&(?=#?[A-Za-z0-9]+;)"

    private static let destinationDelimiters = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "()<>\\"))
}
