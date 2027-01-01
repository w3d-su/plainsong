import Foundation

/// Recognizes an entire inline link before the Link command removes its destination.
enum MarkdownLinkSelection {
    static let maximumDestinationParenthesisDepth = 32

    static func label(in selection: String) -> String? {
        guard selection.first == "[", selection.last == ")",
              !selection.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                  .contains(where: { $0.allSatisfy(\.isWhitespace) })
        else { return nil }
        var src = selection[...]
        guard src.popFirst() == "[",
              let label = balancedContents(in: &src, opening: "[", closing: "]"),
              consumeDestinationAndTitle(in: &src), src.isEmpty, !containsInlineLink(label)
        else { return nil }
        return String(label)
    }

    /// Consumes the `(destination "title")` that follows a link's label.
    private static func consumeDestinationAndTitle(in src: inout Substring) -> Bool {
        guard src.popFirst() == "(" else { return false }
        src = src.drop(while: \.isWhitespace)
        if src.first == "<" {
            src.removeFirst()
            guard let dest = balancedContents(in: &src, opening: "<", closing: ">", allowsNesting: false),
                  !dest.contains(where: \.isNewline) else { return false }
        } else if !consumeBareDestination(in: &src) { return false }
        if src.first?.isWhitespace == true {
            src = src.drop(while: \.isWhitespace)
            if let quote = src.first, quote == "\"" || quote == "'" || quote == "(" {
                src.removeFirst()
                guard balancedContents(
                    in: &src,
                    opening: quote,
                    closing: quote == "(" ? ")" : quote,
                    allowsNesting: false
                ) != nil
                else { return false }
                src = src.drop(while: \.isWhitespace)
            }
        }
        return src.popFirst() == ")"
    }

    /// Links cannot contain other links (CommonMark §6.3): the innermost one wins, so a label
    /// holding an inline link means the selection was never one link. Images may sit in a
    /// label, and their destinations are not link text. One pass with a bracket stack; code
    /// spans and escapes are skipped. Reference links need the document's definitions and
    /// are not detected.
    private static func containsInlineLink(_ label: Substring) -> Bool {
        var src = label, openers: [Bool] = [], backticks: [Int: [Range<String.Index>]]?
        while let ch = src.first {
            switch ch {
            case "\\":
                src.removeFirst()
                if isASCIIPunct(src.first) { src.removeFirst() }
            case "`": skipBacktickRun(in: &src, text: label, runs: &backticks)
            case "!" where src.dropFirst().first == "[":
                src.removeFirst(2)
                openers.append(true)
            case "[":
                src.removeFirst()
                openers.append(false)
            case "]":
                src.removeFirst()
                var rest = src
                guard let isImage = openers.popLast(), consumeDestinationAndTitle(in: &rest) else { continue }
                if !isImage { return true }
                src = rest
            default: src.removeFirst()
            }
        }
        return false
    }

    private static func consumeBareDestination(in src: inout Substring) -> Bool {
        var depth = 0
        while let ch = src.first, !ch.isWhitespace {
            if let ascii = ch.asciiValue, ascii < 0x20 || ascii == 0x7F { return false }
            if ch == ")", depth == 0 { break }
            src.removeFirst()
            switch ch {
            case "\\": if isASCIIPunct(src.first) { src.removeFirst() }
            case "(":
                depth += 1
                guard depth <= maximumDestinationParenthesisDepth else { return false }
            case ")": depth -= 1
            default: break
            }
        }
        return depth == 0
    }

    private static func balancedContents(
        in src: inout Substring, opening: Character, closing: Character, allowsNesting: Bool = true
    ) -> Substring? {
        let orig = src
        var depth = 1, backticks: [Int: [Range<String.Index>]]?
        while let ch = src.first {
            let idx = src.startIndex
            src.removeFirst()
            if ch == "\\", isASCIIPunct(src.first) {
                src.removeFirst()
            } else if opening == "[", ch == "`" {
                src = orig[idx...]
                skipBacktickRun(in: &src, text: orig, runs: &backticks)
            } else if ch == closing {
                depth -= 1
                if depth == 0 { return orig[..<idx] }
            } else if ch == opening {
                guard allowsNesting else { return nil }
                depth += 1
            }
        }
        return nil
    }

    private static func skipBacktickRun(
        in src: inout Substring,
        text: Substring,
        runs: inout [Int: [Range<String.Index>]]?
    ) {
        let start = src.startIndex
        if runs == nil {
            var map: [Int: [Range<String.Index>]] = [:], end = text.endIndex
            while end > text.startIndex {
                var pos = text.index(before: end)
                if text[pos] == "`" {
                    while pos > text.startIndex, text[text.index(before: pos)] == "`" {
                        pos = text.index(before: pos)
                    }
                    map[text.distance(from: pos, to: end), default: []].append(pos ..< end)
                }
                end = pos
            }
            runs = map
        }
        src = src.drop { $0 == "`" }
        let len = text.distance(from: start, to: src.startIndex)
        while let next = runs?[len]?.popLast() {
            if next.lowerBound >= src.startIndex {
                src = text[next.upperBound...]
                return
            }
        }
    }

    private static func isASCIIPunct(_ ch: Character?) -> Bool {
        ch?.asciiValue
            .map { UInt16($0).isASCIIPunctuation } == true
    }
}

public enum SmartPaste {
    private static let disallowedSchemes: Set<String> = ["javascript", "vbscript", "data"]
    private static let opaqueLinkSchemes: Set<String> = ["mailto", "tel"]
    private static let delimiters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "()<>\\"))
    /// An `&` that can start a character reference, such as `&amp;` or `&#10;`. The semicolon is
    /// required, so `?a=1&copy=2` does not match. A name that Markdown does not know also matches,
    /// which changes nothing for the reader.
    private static let characterReferenceAmpersand = "&(?=#?[A-Za-z0-9]+;)"

    public static func isSingleURL(_ candidate: String) -> Bool {
        guard !candidate.isEmpty, candidate.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !candidate.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }),
              let url = URL(string: candidate), let scheme = url.scheme?.lowercased(),
              !scheme.isEmpty, !disallowedSchemes.contains(scheme) else { return false }
        if scheme == "http" || scheme == "https" { return url.host?.isEmpty == false }
        // Any `word:rest` text parses with a scheme (`localhost:3000`, `Foo::bar`, `note:draft`),
        // so require content after `://` or an explicitly supported opaque scheme.
        let payload = candidate.dropFirst(scheme.count + 1)
        if payload.hasPrefix("//") { return payload.count > 2 }
        return !payload.isEmpty && opaqueLinkSchemes.contains(scheme)
    }

    public static func linkReplacement(selection: String, url: String) -> String? {
        !selection.isEmpty && isSingleURL(url) ? "[\(selection)](\(markdownDestination(url)))" : nil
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
        // Scalars, not characters: CR LF and a delimiter with a combining mark are one character.
        for scalar in path.unicodeScalars {
            switch scalar {
            case "%": result += "%25"
            case "\\": result += "%5C"
            case "\r": result += "%0D"
            case "\n": result += "%0A"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result.replacingOccurrences(of: characterReferenceAmpersand, with: "%26", options: .regularExpression)
    }

    /// A pasted query or fragment is already valid in a bare Markdown destination.
    /// Quote delimiters that would end the link, and escape punctuation inside
    /// the angle brackets, including a final backslash before the closing bracket.
    /// Neither caller passes a line break: a URL with one is refused, an image path encodes it.
    static func markdownDestination(_ destination: String) -> String {
        guard destination.rangeOfCharacter(from: delimiters) != nil else {
            return escapingCharacterReferences(destination)
        }
        var result = "<"
        for scalar in destination.unicodeScalars {
            if scalar == "\\" || scalar == "<" || scalar == ">" { result += "\\" }
            result.unicodeScalars.append(scalar)
        }
        return escapingCharacterReferences(result + ">")
    }

    /// Markdown reads `&amp;` as `&` in both destination forms. `\&` keeps the text as pasted.
    /// The replacement is a template in which a backslash is special, so it is doubled: `\&`
    /// alone would write a plain `&`.
    private static func escapingCharacterReferences(_ destination: String) -> String {
        destination.replacingOccurrences(of: characterReferenceAmpersand, with: #"\\&"#, options: .regularExpression)
    }
}
