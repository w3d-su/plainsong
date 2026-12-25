import Foundation

/// Recognizes an entire inline link before the Link command removes its destination.
enum MarkdownLinkSelection {
    static let maximumDestinationParenthesisDepth = 32

    static func label(in selection: String) -> String? {
        guard selection.first == "[", selection.last == ")" else { return nil }
        let lines = selection.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard !lines.contains(where: { $0.allSatisfy(\.isWhitespace) }) else { return nil }
        var source = selection[...]
        guard source.popFirst() == "[",
              let label = balancedContents(in: &source, opening: "[", closing: "]"),
              consumeDestinationAndTitle(in: &source), source.isEmpty,
              !containsInlineLink(label)
        else { return nil }
        return String(label)
    }

    private static func consumeDestinationAndTitle(in source: inout Substring) -> Bool {
        guard source.popFirst() == "(" else { return false }
        source = source.drop(while: \.isWhitespace)
        guard consumeDestination(in: &source) else { return false }
        if source.first?.isWhitespace == true {
            source = source.drop(while: \.isWhitespace)
            guard consumeOptionalTitle(in: &source) else { return false }
        }
        return source.popFirst() == ")"
    }

    private static func containsInlineLink(_ label: Substring) -> Bool {
        var source = label
        var openers: [Bool] = []
        var backticks: [Int: [Range<String.Index>]]?
        while let ch = source.first {
            switch ch {
            case "\\":
                source.removeFirst()
                if source.first?.isASCIIPunctuation == true { source.removeFirst() }
            case "`": skipBacktickRun(in: &source, text: label, runs: &backticks)
            case "!" where source.dropFirst().first == "[":
                source.removeFirst(2)
                openers.append(true)
            case "[":
                source.removeFirst()
                openers.append(false)
            case "]":
                source.removeFirst()
                var rest = source
                guard let isImage = openers.popLast(), consumeDestinationAndTitle(in: &rest) else { continue }
                if !isImage { return true }
                source = rest
            default: source.removeFirst()
            }
        }
        return false
    }

    private static func consumeDestination(in source: inout Substring) -> Bool {
        if source.first == "<" {
            source.removeFirst()
            guard let dest = balancedContents(in: &source, opening: "<", closing: ">", allowsNesting: false) else {
                return false
            }
            return !dest.contains(where: \.isNewline)
        }
        return consumeBareDestination(in: &source)
    }

    private static func consumeBareDestination(in source: inout Substring) -> Bool {
        var depth = 0
        while let ch = source.first, !ch.isWhitespace {
            if let ascii = ch.asciiValue, ascii < 0x20 || ascii == 0x7F { return false }
            if ch == ")", depth == 0 { break }
            source.removeFirst()
            if ch == "\\" {
                if source.first?.isASCIIPunctuation == true { source.removeFirst() }
            } else if ch == "(" {
                depth += 1
                guard depth <= maximumDestinationParenthesisDepth else { return false }
            } else if ch == ")" {
                depth -= 1
            }
        }
        return depth == 0
    }

    private static func consumeOptionalTitle(in source: inout Substring) -> Bool {
        guard let quote = source.first, ["\"", "'", "("].contains(quote) else { return true }
        source.removeFirst()
        let close: Character = quote == "(" ? ")" : quote
        guard balancedContents(in: &source, opening: quote, closing: close, allowsNesting: false) != nil
        else { return false }
        source = source.drop(while: \.isWhitespace)
        return true
    }

    private static func balancedContents(
        in source: inout Substring, opening: Character, closing: Character, allowsNesting: Bool = true
    ) -> Substring? {
        let original = source
        var depth = 1
        var backticks: [Int: [Range<String.Index>]]?
        while let ch = source.first {
            let idx = source.startIndex
            source.removeFirst()
            if ch == "\\", source.first?.isASCIIPunctuation == true {
                source.removeFirst()
            } else if opening == "[", ch == "`" {
                source = original[idx...]
                skipBacktickRun(in: &source, text: original, runs: &backticks)
            } else if ch == closing {
                depth -= 1
                if depth == 0 { return original[..<idx] }
            } else if ch == opening {
                guard allowsNesting else { return nil }
                depth += 1
            }
        }
        return nil
    }

    private static func skipBacktickRun(
        in source: inout Substring, text: Substring, runs: inout [Int: [Range<String.Index>]]?
    ) {
        let start = source.startIndex
        if runs == nil { runs = backtickRuns(in: text) }
        source = source.drop(while: { $0 == "`" })
        let length = text.distance(from: start, to: source.startIndex)
        while let next = runs?[length]?.popLast() {
            if next.lowerBound >= source.startIndex {
                source = text[next.upperBound...]
                return
            }
        }
    }

    private static func backtickRuns(in text: Substring) -> [Int: [Range<String.Index>]] {
        var runs: [Int: [Range<String.Index>]] = [:]
        var end = text.endIndex
        while end > text.startIndex {
            var start = text.index(before: end)
            if text[start] == "`" {
                while start > text.startIndex, text[text.index(before: start)] == "`" {
                    start = text.index(before: start)
                }
                runs[text.distance(from: start, to: end), default: []].append(start ..< end)
            }
            end = start
        }
        return runs
    }
}

public enum SmartPaste {
    private static let allowedSchemes: Set<String> = ["http", "https", "mailto", "tel", "ftp"]
    private static let hostRequiredSchemes: Set<String> = ["http", "https", "ftp"]
    private static let destinationDelimiters = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "()<>#?"))

    public static func isSingleURL(_ candidate: String) -> Bool {
        guard !candidate.isEmpty,
              candidate.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URL(string: candidate),
              let rawScheme = url.scheme, !rawScheme.isEmpty
        else { return false }
        let scheme = rawScheme.lowercased()
        guard allowedSchemes.contains(scheme) else { return false }
        if hostRequiredSchemes.contains(scheme) { return url.host?.isEmpty == false }
        guard let colon = candidate.firstIndex(of: ":") else { return false }
        return !candidate[candidate.index(after: colon)...].isEmpty
    }

    public static func linkReplacement(selection: String, url: String) -> String? {
        guard !selection.isEmpty, isSingleURL(url) else { return nil }
        return "[\(selection)](\(url))"
    }

    public static func imageInsertion(relativePath: String) -> String {
        "![](\(markdownDestination(relativePath)))"
    }

    static func markdownDestination(_ relativePath: String) -> String {
        let sanitized = relativePath
            .replacingOccurrences(of: "\r", with: "%0D")
            .replacingOccurrences(of: "\n", with: "%0A")
        guard sanitized.rangeOfCharacter(from: destinationDelimiters) != nil else { return sanitized }
        var escaped = ""
        escaped.reserveCapacity(sanitized.count + 4)
        for ch in sanitized {
            if ch == "<" {
                escaped += "\\<"
            } else if ch == ">" {
                escaped += "\\>"
            } else {
                escaped.append(ch)
            }
        }
        var trailingBackslashes = 0
        for ch in escaped.reversed() where ch == "\\" {
            trailingBackslashes += 1
        }
        if trailingBackslashes % 2 == 1 { escaped += "\\" }
        return "<\(escaped)>"
    }
}

private extension Character {
    var isASCIIPunctuation: Bool {
        guard let code = asciiValue else { return false }
        return (33 ... 47).contains(code) || (58 ... 64).contains(code)
            || (91 ... 96).contains(code) || (123 ... 126).contains(code)
    }
}
