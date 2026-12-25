import Foundation

enum FormattingEditing {
    static func apply(
        _ command: MarkdownFormattingCommand, to text: String, selection: NSRange, fileKind: FileKind
    ) -> MarkdownEditResult? {
        switch command {
        case .bold: toggleDelimiter("**", in: text, selection: selection)
        case .italic: toggleDelimiter("*", in: text, selection: selection)
        case .strikethrough: toggleDelimiter("~~", in: text, selection: selection)
        case .inlineCode: toggleDelimiter("`", in: text, selection: selection)
        case .link: toggleLink(in: text, selection: selection)
        case let .heading(level): toggleHeading(level: level, in: text, selection: selection)
        case .paragraph: stripHeading(in: text, selection: selection)
        case .quote: toggleQuote(in: text, selection: selection)
        case .codeFence: toggleCodeFence(in: text, selection: selection)
        case .insertInlineMath: MathEditing.insertInlineMath(in: text, selection: selection, fileKind: fileKind)
        case .insertDisplayMath: MathEditing.insertDisplayMath(in: text, selection: selection, fileKind: fileKind)
        }
    }

    private static func toggleDelimiter(_ delimiter: String, in text: String, selection: NSRange) -> MarkdownEditResult? {
        let delimLen = MarkdownTextEditingSupport.utf16Length(delimiter)
        if selection.length == 0 {
            return MarkdownTextEditingSupport.replacement(
                range: selection, string: delimiter + delimiter,
                selection: NSRange(location: selection.location + delimLen, length: 0)
            )
        }
        let storage = text as NSString
        let selected = storage.substring(with: selection)

        if selection.length >= delimLen * 2, selected.hasPrefix(delimiter), selected.hasSuffix(delimiter) {
            let isBoldNotItalic = delimiter == "*" && selected.hasPrefix("**") && selected.hasSuffix("**")
                && !(selected.hasPrefix("***") && selected.hasSuffix("***"))
            let innerRange = NSRange(location: selection.location + delimLen, length: selection.length - delimLen * 2)
            let inner = storage.substring(with: innerRange)
            if !isBoldNotItalic, !inner.contains(delimiter) {
                return MarkdownTextEditingSupport.replacement(
                    range: selection, string: inner,
                    selection: NSRange(location: selection.location, length: innerRange.length)
                )
            }
        }

        let before = selection.location - delimLen
        let after = NSMaxRange(selection)
        let hasOuter = before >= 0
            && MarkdownTextEditingSupport.hasString(delimiter, at: before, in: storage)
            && MarkdownTextEditingSupport.hasString(delimiter, at: after, in: storage)
        if hasOuter {
            let outerIsBoldOnly = delimiter == "*"
                && before > 0 && MarkdownTextEditingSupport.hasString("*", at: before - 1, in: storage)
                && MarkdownTextEditingSupport.hasString("*", at: after + 1, in: storage)
                && !(before > 1 && MarkdownTextEditingSupport.hasString("*", at: before - 2, in: storage)
                    && MarkdownTextEditingSupport.hasString("*", at: after + 2, in: storage))
            if !outerIsBoldOnly, !selected.contains(delimiter) {
                return MarkdownTextEditingSupport.replacement(
                    range: NSRange(location: before, length: selection.length + delimLen * 2),
                    string: selected,
                    selection: NSRange(location: before, length: selection.length)
                )
            }
        }

        return MarkdownTextEditingSupport.replacement(
            range: selection, string: delimiter + selected + delimiter,
            selection: NSRange(location: selection.location + delimLen, length: selection.length)
        )
    }

    private static func toggleLink(in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard selection.length > 0 else {
            return MarkdownTextEditingSupport.replacement(
                range: selection, string: "[]()", selection: NSRange(location: selection.location + 1, length: 0)
            )
        }
        let selected = MarkdownTextEditingSupport.substring(selection, in: text)
        if let label = MarkdownLinkSelection.label(in: selected) {
            return MarkdownTextEditingSupport.replacement(
                range: selection, string: label,
                selection: NSRange(location: selection.location, length: MarkdownTextEditingSupport.utf16Length(label))
            )
        }
        let replacement = "[\(selected)]()"
        return MarkdownTextEditingSupport.replacement(
            range: selection, string: replacement,
            selection: NSRange(location: selection.location + MarkdownTextEditingSupport.utf16Length("[\(selected)]("), length: 0)
        )
    }

    private static func toggleHeading(level: Int, in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard (1 ... 6).contains(level) else { return nil }
        let lines = MarkdownTextEditingSupport.lines(overlapping: selection, in: text)
        guard !lines.isEmpty else { return nil }
        let desired = String(repeating: "#", count: level) + " "
        if lines.count == 1 {
            let line = lines[0]
            let existing = headingPrefix(in: line.text)
            let prefix = existing?.level == level ? "" : desired
            let range = NSRange(
                location: line.range.location + (existing?.range.location ?? MarkdownTextEditingSupport.leadingWhitespaceLength(in: line.text)),
                length: existing?.range.length ?? 0
            )
            return MarkdownTextEditingSupport.replacement(
                range: range, string: prefix,
                selection: mapped(selection, replacing: range, withLength: MarkdownTextEditingSupport.utf16Length(prefix))
            )
        }
        guard let replacementRange = MarkdownTextEditingSupport.replacementRange(covering: lines) else { return nil }
        let allAtLevel = lines.allSatisfy { headingPrefix(in: $0.text)?.level == level || MarkdownTextEditingSupport.isBlank($0.text) }
        let transformed = MarkdownTextEditingSupport.joinedLineText(lines, in: text) { line in
            guard !MarkdownTextEditingSupport.isBlank(line.text) else { return line.text }
            let storage = line.text as NSString
            if let existing = headingPrefix(in: line.text) {
                let prefix = allAtLevel ? "" : desired
                return storage.substring(to: existing.range.location) + prefix + storage.substring(from: NSMaxRange(existing.range))
            }
            let indent = MarkdownTextEditingSupport.leadingWhitespaceLength(in: line.text)
            return storage.substring(to: indent) + desired + storage.substring(from: indent)
        }
        return MarkdownTextEditingSupport.replacement(
            range: replacementRange, string: transformed,
            selection: NSRange(location: replacementRange.location, length: MarkdownTextEditingSupport.utf16Length(transformed))
        )
    }

    private static func stripHeading(in text: String, selection: NSRange) -> MarkdownEditResult? {
        let lines = MarkdownTextEditingSupport.lines(overlapping: selection, in: text)
        if lines.count == 1 {
            let line = lines[0]
            guard let existing = headingPrefix(in: line.text) else { return nil }
            let range = NSRange(location: line.range.location + existing.range.location, length: existing.range.length)
            return MarkdownTextEditingSupport.replacement(
                range: range, string: "", selection: mapped(selection, replacing: range, withLength: 0)
            )
        }
        guard let replacementRange = MarkdownTextEditingSupport.replacementRange(covering: lines) else { return nil }
        var changed = false
        let transformed = MarkdownTextEditingSupport.joinedLineText(lines, in: text) { line in
            guard let existing = headingPrefix(in: line.text) else { return line.text }
            changed = true
            let storage = line.text as NSString
            return storage.substring(to: existing.range.location) + storage.substring(from: NSMaxRange(existing.range))
        }
        guard changed else { return nil }
        return MarkdownTextEditingSupport.replacement(
            range: replacementRange, string: transformed,
            selection: NSRange(location: replacementRange.location, length: MarkdownTextEditingSupport.utf16Length(transformed))
        )
    }

    private static func toggleQuote(in text: String, selection: NSRange) -> MarkdownEditResult? {
        let lines = MarkdownTextEditingSupport.lines(overlapping: selection, in: text)
        guard let replacementRange = MarkdownTextEditingSupport.replacementRange(covering: lines) else { return nil }
        let allQuoted = lines.allSatisfy { quotePrefixRange(in: $0.text) != nil || MarkdownTextEditingSupport.isBlank($0.text) }
        let transformed = MarkdownTextEditingSupport.joinedLineText(lines, in: text) { line in
            if allQuoted {
                guard let quoteRange = quotePrefixRange(in: line.text) else { return line.text }
                let storage = line.text as NSString
                return storage.substring(to: quoteRange.location) + storage.substring(from: NSMaxRange(quoteRange))
            }
            return MarkdownTextEditingSupport.isBlank(line.text) ? line.text : "> \(line.text)"
        }
        guard MarkdownTextEditingSupport.substring(replacementRange, in: text) != transformed else { return nil }
        let newLength = MarkdownTextEditingSupport.utf16Length(transformed)
        let newSelection = selection.length == 0
            ? NSRange(
                location: max(replacementRange.location, selection.location + newLength - replacementRange.length),
                length: 0
            )
            : NSRange(location: replacementRange.location, length: newLength)
        return MarkdownTextEditingSupport.replacement(range: replacementRange, string: transformed, selection: newSelection)
    }

    private static func toggleCodeFence(in text: String, selection: NSRange) -> MarkdownEditResult? {
        let line = MarkdownTextEditingSupport.line(containing: selection.location, in: text)
        let newline = MarkdownTextEditingSupport.insertedLineTerminator(on: line, in: text)
        let nlLen = MarkdownTextEditingSupport.utf16Length(newline)
        if selection.length > 0 {
            let selected = MarkdownTextEditingSupport.substring(selection, in: text)
            for term in [newline, "\r\n", "\n", "\r"] {
                let open = "```\(term)"
                let close = "\(term)```"
                let openLen = 3 + MarkdownTextEditingSupport.utf16Length(term)
                if selection.length >= openLen * 2, selected.hasPrefix(open), selected.hasSuffix(close) {
                    let innerRange = NSRange(location: selection.location + openLen, length: selection.length - openLen * 2)
                    let inner = MarkdownTextEditingSupport.substring(innerRange, in: text)
                    return MarkdownTextEditingSupport.replacement(
                        range: selection, string: inner,
                        selection: NSRange(location: selection.location, length: innerRange.length)
                    )
                }
            }
            return MarkdownTextEditingSupport.replacement(
                range: selection, string: "```\(newline)\(selected)\(newline)```",
                selection: NSRange(location: selection.location + 3 + nlLen, length: selection.length)
            )
        }
        return MarkdownTextEditingSupport.replacement(
            range: selection, string: "```\(newline)\(newline)```",
            selection: NSRange(location: selection.location + 3 + nlLen, length: 0)
        )
    }

    private static func headingPrefix(in line: String) -> (level: Int, range: NSRange)? {
        let storage = line as NSString
        var index = 0
        var leadingSpaces = 0
        while index < storage.length, storage.character(at: index) == 32, leadingSpaces < 3 {
            index += 1
            leadingSpaces += 1
        }
        let hashStart = index
        while index < storage.length, storage.character(at: index) == 35 { index += 1 }
        let level = index - hashStart
        guard (1 ... 6).contains(level), index < storage.length,
              storage.character(at: index) == 32 || storage.character(at: index) == 9
        else { return nil }
        return (level, NSRange(location: hashStart, length: level + 1))
    }

    private static func quotePrefixRange(in line: String) -> NSRange? {
        let storage = line as NSString
        var index = 0
        while index < storage.length, storage.character(at: index) == 32 || storage.character(at: index) == 9 { index += 1 }
        guard index < storage.length, storage.character(at: index) == 62 else { return nil }
        let hasSpace = index + 1 < storage.length && storage.character(at: index + 1) == 32
        return NSRange(location: index, length: hasSpace ? 2 : 1)
    }

    private static func mapped(_ selection: NSRange, replacing range: NSRange, withLength newLength: Int) -> NSRange {
        func map(_ offset: Int) -> Int {
            if offset < range.location { return offset }
            if offset >= NSMaxRange(range) { return offset + newLength - range.length }
            return range.location + newLength
        }
        let start = map(selection.location)
        return NSRange(location: start, length: max(0, map(NSMaxRange(selection)) - start))
    }
}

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
                source.removeFirst(2); openers.append(true)
            case "[": source.removeFirst(); openers.append(false)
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
        var depth = 0
        while let ch = source.first, !ch.isWhitespace {
            if let ascii = ch.asciiValue, ascii < 0x20 || ascii == 0x7F { return false }
            if ch == ")", depth == 0 { break }
            source.removeFirst()
            switch ch {
            case "\\": if source.first?.isASCIIPunctuation == true { source.removeFirst() }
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
        guard balancedContents(in: &source, opening: quote, closing: close, allowsNesting: false) != nil else { return false }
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
            if ch == "\\", source.first?.isASCIIPunctuation == true { source.removeFirst() }
            else if opening == "[", ch == "`" {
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
            if next.lowerBound >= source.startIndex { source = text[next.upperBound...]; return }
        }
    }

    private static func backtickRuns(in text: Substring) -> [Int: [Range<String.Index>]] {
        var runs: [Int: [Range<String.Index>]] = [:]
        var end = text.endIndex
        while end > text.startIndex {
            var start = text.index(before: end)
            if text[start] == "`" {
                while start > text.startIndex, text[text.index(before: start)] == "`" { start = text.index(before: start) }
                runs[text.distance(from: start, to: end), default: []].append(start ..< end)
            }
            end = start
        }
        return runs
    }
}

private extension Character {
    var isASCIIPunctuation: Bool {
        guard let v = asciiValue else { return false }
        return (33 ... 47).contains(v) || (58 ... 64).contains(v) || (91 ... 96).contains(v) || (123 ... 126).contains(v)
    }
}
