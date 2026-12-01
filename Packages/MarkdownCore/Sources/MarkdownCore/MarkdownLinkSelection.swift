import Foundation

/// Recognizes an entire inline link before the Link command removes its destination.
enum MarkdownLinkSelection {
    static func label(in selection: String) -> String? {
        guard selection.first == "[", selection.last == ")" else { return nil }
        // Inline links cannot contain a paragraph break.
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

    /// Consumes the `(destination "title")` that follows a link's label.
    private static func consumeDestinationAndTitle(in source: inout Substring) -> Bool {
        guard source.popFirst() == "(" else { return false }
        source = source.drop(while: { $0.isWhitespace })
        guard consumeDestination(in: &source) else { return false }
        if source.first?.isWhitespace == true {
            source = source.drop(while: { $0.isWhitespace })
            guard consumeOptionalTitle(in: &source) else { return false }
        }
        return source.popFirst() == ")"
    }

    /// Links cannot contain other links (CommonMark §6.3): the innermost one wins, so a label
    /// holding an inline link means the selection was never one link. Images may sit in a
    /// label, and their destinations are not link text. One pass with a bracket stack; code
    /// spans and escapes are skipped. Reference links need the document's definitions and
    /// are not detected.
    private static func containsInlineLink(_ label: Substring) -> Bool {
        var source = label
        var openers: [Bool] = [] // `true` for an image's `![`
        var backticks: [Int: [Range<String.Index>]]?
        while let character = source.first {
            switch character {
            case "\\":
                source.removeFirst()
                if source.first?.isASCIIPunctuation == true { source.removeFirst() }
            case "`":
                skipBacktickRun(in: &source, text: label, runs: &backticks)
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
            default:
                source.removeFirst()
            }
        }
        return false
    }

    /// Unescaped parentheses a destination may nest, as in micromark
    /// (`linkResourceDestinationBalanceMax`), which renders the preview. The bound also keeps
    /// `containsInlineLink` linear: each destination scan that fails runs at most this many
    /// fragments past its start, so `[x](` repeated is not rescanned to the end each time.
    static let maximumDestinationParenthesisDepth = 32

    private static func consumeDestination(in source: inout Substring) -> Bool {
        if source.first == "<" {
            source.removeFirst()
            guard let destination = balancedContents(in: &source, opening: "<", closing: ">", allowsNesting: false)
            else { return false }
            return !destination.contains(where: \.isNewline)
        }
        var depth = 0
        while let character = source.first, !character.isWhitespace {
            if character == ")", depth == 0 { break }
            source.removeFirst()
            switch character {
            case "\\":
                if source.first?.isASCIIPunctuation == true { source.removeFirst() }
            case "(":
                depth += 1
                guard depth <= maximumDestinationParenthesisDepth else { return false }
            case ")": depth -= 1
            default: break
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
        source = source.drop(while: { $0.isWhitespace })
        return true
    }

    private static func balancedContents(
        in source: inout Substring, opening: Character, closing: Character, allowsNesting: Bool = true
    ) -> Substring? {
        let original = source
        var depth = 1
        var backticks: [Int: [Range<String.Index>]]?
        while let character = source.first {
            let index = source.startIndex
            source.removeFirst()
            if character == "\\", source.first?.isASCIIPunctuation == true {
                source.removeFirst()
            } else if opening == "[", character == "`" {
                source = original[index...]
                skipBacktickRun(in: &source, text: original, runs: &backticks)
            } else if character == closing {
                depth -= 1
                if depth == 0 { return original[..<index] }
            } else if character == opening {
                guard allowsNesting else { return nil }
                depth += 1
            }
        }
        return nil
    }

    /// Skips the code span the backtick run at the start of `source` opens, or only that run
    /// when no equal-length run closes it. `source` is a suffix of `text`, and `runs` caches
    /// `backtickRuns(in: text)`.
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

    /// Store equal-length delimiters in reverse order so an unmatched opener stays
    /// literal and repeated searches never rescan the rest of a large selection.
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

private extension Character {
    var isASCIIPunctuation: Bool {
        guard let asciiValue else { return false }
        return (33 ... 47).contains(asciiValue) || (58 ... 64).contains(asciiValue)
            || (91 ... 96).contains(asciiValue) || (123 ... 126).contains(asciiValue)
    }
}
