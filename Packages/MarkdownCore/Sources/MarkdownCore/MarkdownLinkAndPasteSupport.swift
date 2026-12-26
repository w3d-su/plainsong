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

    private static func containsInlineLink(_ label: Substring) -> Bool {
        var src = label, openers: [Bool] = [], backticks: [Int: [Range<String.Index>]]?
        while let ch = src.first {
            switch ch {
            case "\\":
                src.removeFirst()
                if isASCIIPunct(src.first) { src.removeFirst() }
            case "`": skipBacktickRun(in: &src, text: label, runs: &backticks)
            case "!" where src.dropFirst().first == "[": src.removeFirst(2); openers.append(true)
            case "[": src.removeFirst(); openers.append(false)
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
            case "(": depth += 1; guard depth <= maximumDestinationParenthesisDepth else { return false }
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
            let idx = src.startIndex; src.removeFirst()
            if ch == "\\", isASCIIPunct(src.first) {
                src.removeFirst()
            } else if opening == "[", ch == "`" {
                src = orig[idx...]; skipBacktickRun(in: &src, text: orig, runs: &backticks)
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
            if next.lowerBound >= src.startIndex { src = text[next.upperBound...]; return }
        }
    }

    private static func isASCIIPunct(_ ch: Character?) -> Bool {
        ch?.asciiValue
            .map { UInt16($0).isASCIIPunctuation } == true
    }
}

public enum SmartPaste {
    private static let allowedSchemes: Set<String> = ["http", "https", "mailto", "tel", "ftp"]
    private static let hostRequiredSchemes: Set<String> = ["http", "https", "ftp"]
    private static let delimiters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "()<>#?"))

    public static func isSingleURL(_ candidate: String) -> Bool {
        guard !candidate.isEmpty, candidate.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URL(string: candidate), let scheme = url.scheme?.lowercased(), allowedSchemes.contains(scheme)
        else { return false }
        if hostRequiredSchemes.contains(scheme) { return url.host?.isEmpty == false }
        return candidate.firstIndex(of: ":").map { !candidate[candidate.index(after: $0)...].isEmpty } ?? false
    }

    public static func linkReplacement(selection: String, url: String) -> String? {
        !selection.isEmpty && isSingleURL(url) ? "[\(selection)](\(url))" : nil
    }

    public static func imageInsertion(relativePath: String) -> String {
        "![](\(markdownDestination(relativePath)))"
    }

    static func markdownDestination(_ relativePath: String) -> String {
        let clean = relativePath.replacingOccurrences(of: "\r", with: "%0D").replacingOccurrences(of: "\n", with: "%0A")
        guard clean.rangeOfCharacter(from: delimiters) != nil else { return clean }
        var escaped = clean.replacingOccurrences(of: "<", with: "\\<").replacingOccurrences(of: ">", with: "\\>")
        if escaped.reversed().prefix(while: { $0 == "\\" }).count % 2 == 1 { escaped += "\\" }
        return "<\(escaped)>"
    }
}
