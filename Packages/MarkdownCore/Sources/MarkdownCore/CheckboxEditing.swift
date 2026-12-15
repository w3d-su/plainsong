import Foundation

public extension MarkdownEditing {
    /// The state character in a task on the preview's one-based source line. Only LF,
    /// CR and CRLF end a line for the parser, unlike NSString's lineRange(for:).
    static func previewCheckboxStateRange(in text: String, line: Int) -> Range<String.Index>? {
        guard line > 0 else { return nil }
        var start = text.startIndex
        for _ in 1 ..< line {
            guard let newline = text.utf8[start...].firstIndex(where: { $0 == 10 || $0 == 13 }) else { return nil }
            start = text.index(after: newline)
        }
        var remaining = text[start...]
        if line == 1, remaining.first == "\u{FEFF}" { remaining.removeFirst() }
        while !remaining.isEmpty {
            remaining = remaining.drop(while: isTaskSpace)
            if remaining.first == ">" {
                remaining.removeFirst()
                continue
            }
            guard consumeListMarker(&remaining) else { return nil }
            remaining = remaining.drop(while: isTaskSpace)
            if remaining.first == "[" { return taskMarker(in: remaining.dropFirst()) }
        }
        return nil
    }

    private static func taskMarker(in suffix: Substring) -> Range<String.Index>? {
        guard let state = suffix.first, isTaskSpace(state) || state == "x" || state == "X" else { return nil }
        let closing = suffix.index(after: suffix.startIndex)
        guard closing < suffix.endIndex, suffix[closing] == "]" else { return nil }
        switch suffix[suffix.index(after: closing)...].first {
        case nil, " ", "\t", "\n", "\r", "\r\n": return suffix.startIndex ..< closing
        default: return nil
        }
    }

    private static func isTaskSpace(_ character: Character) -> Bool {
        character == " " || character == "\t"
    }

    private static func consumeListMarker(_ remaining: inout Substring) -> Bool {
        switch remaining.first {
        case "-", "*", "+":
            remaining.removeFirst()
        default:
            let digits = remaining.prefix(10).prefix { $0.isASCII && $0.isNumber }
            guard (1 ... 9).contains(digits.count) else { return false }
            remaining = remaining[digits.endIndex...]
            guard remaining.first == "." || remaining.first == ")" else { return false }
            remaining.removeFirst()
        }
        return remaining.first.map(isTaskSpace) == true
    }
}

enum CheckboxEditing {
    static func toggle(in text: String, selection: NSRange) -> MarkdownEditResult? {
        let lines = MarkdownTextEditingSupport.lines(overlapping: selection, in: text)
        guard let replacementRange = MarkdownTextEditingSupport.replacementRange(covering: lines) else {
            return nil
        }

        let original = MarkdownTextEditingSupport.substring(replacementRange, in: text)
        let replacement = MarkdownTextEditingSupport.joinedLineText(lines, in: text) { line in
            toggleLine(line.text)
        }

        guard replacement != original else { return nil }

        if selection.length == 0 {
            let cursorOffset = selection.location - replacementRange.location
            let mappedOffset = mappedCursorOffset(
                from: original,
                to: replacement,
                cursorOffset: cursorOffset
            )
            return MarkdownTextEditingSupport.replacement(
                range: replacementRange,
                string: replacement,
                selection: NSRange(
                    location: max(replacementRange.location, replacementRange.location + mappedOffset),
                    length: 0
                )
            )
        }

        return MarkdownTextEditingSupport.replacement(
            range: replacementRange,
            string: replacement,
            selection: NSRange(
                location: replacementRange.location,
                length: MarkdownTextEditingSupport.utf16Length(replacement)
            )
        )
    }

    private static func toggleLine(_ line: String) -> String {
        guard let item = MarkdownListItem(line) else {
            if MarkdownTextEditingSupport.isBlank(line) {
                return "- [ ] "
            }
            return "- [ ] \(line)"
        }

        if item.hasCheckbox {
            let storage = line as NSString
            let prefix = storage.substring(with: NSRange(location: 0, length: item.prefixLength))
            let toggledPrefix: String = if item.checkboxState == " " {
                prefix.replacingOccurrences(of: "[ ]", with: "[x]", options: [], range: nil)
            } else {
                prefix
                    .replacingOccurrences(of: "[x]", with: "[ ]", options: [], range: nil)
                    .replacingOccurrences(of: "[X]", with: "[ ]", options: [], range: nil)
            }
            return toggledPrefix + storage.substring(from: item.prefixLength)
        }

        let storage = line as NSString
        let prefix = storage.substring(with: NSRange(location: 0, length: item.prefixLength))
        return "\(prefix)[ ] \(storage.substring(from: item.prefixLength))"
    }

    private static func mappedCursorOffset(from original: String, to replacement: String, cursorOffset: Int) -> Int {
        let originalUnits = Array(original.utf16)
        let replacementUnits = Array(replacement.utf16)
        let clampedOffset = min(max(cursorOffset, 0), originalUnits.count)

        var commonPrefixLength = 0
        while commonPrefixLength < min(originalUnits.count, replacementUnits.count) {
            guard originalUnits[commonPrefixLength] == replacementUnits[commonPrefixLength] else {
                break
            }
            commonPrefixLength += 1
        }

        var commonSuffixLength = 0
        let remainingOriginalLength = originalUnits.count - commonPrefixLength
        let remainingReplacementLength = replacementUnits.count - commonPrefixLength
        while commonSuffixLength < min(remainingOriginalLength, remainingReplacementLength) {
            let originalIndex = originalUnits.count - commonSuffixLength - 1
            let replacementIndex = replacementUnits.count - commonSuffixLength - 1
            guard originalUnits[originalIndex] == replacementUnits[replacementIndex] else {
                break
            }
            commonSuffixLength += 1
        }

        let originalChangeEnd = originalUnits.count - commonSuffixLength
        let replacementChangeEnd = replacementUnits.count - commonSuffixLength

        if clampedOffset <= commonPrefixLength {
            return clampedOffset
        }
        if clampedOffset >= originalChangeEnd {
            return clampedOffset + replacementUnits.count - originalUnits.count
        }
        return replacementChangeEnd
    }
}
