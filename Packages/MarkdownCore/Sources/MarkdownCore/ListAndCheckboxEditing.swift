import Foundation

public extension MarkdownEditing {
    /// The state character in a task on the preview's one-based source line. Only LF,
    /// CR and CRLF end a line for the parser; scanning UTF-8 bytes keeps combining marks
    /// from merging with `[` or `]`.
    static func previewCheckboxStateRange(in text: String, line: Int) -> Range<String.Index>? {
        guard line > 0 else { return nil }
        let utf8 = text.utf8
        guard var idx = lineStartIndex(in: utf8, oneBasedLine: line) else { return nil }
        while idx < utf8.endIndex {
            skipHorizontalWhitespace(in: utf8, index: &idx)
            guard idx < utf8.endIndex else { return nil }
            if utf8[idx] == 0x3E { idx = utf8.index(after: idx); continue } // '>'
            guard consumeListMarker(in: utf8, index: &idx) else { return nil }
            skipHorizontalWhitespace(in: utf8, index: &idx)
            if idx < utf8.endIndex, utf8[idx] == 0x5B { // '['
                return taskMarkerRange(in: utf8, afterOpenBracket: utf8.index(after: idx))
            }
        }
        return nil
    }

    private static func lineStartIndex(in utf8: String.UTF8View, oneBasedLine line: Int) -> String.Index? {
        var idx = utf8.startIndex
        for _ in 1 ..< line {
            guard let nl = utf8[idx...].firstIndex(where: { $0 == 10 || $0 == 13 }) else { return nil }
            let next = utf8.index(after: nl)
            idx = (utf8[nl] == 13 && next < utf8.endIndex && utf8[next] == 10) ? utf8.index(after: next) : next
        }
        if line == 1, utf8[idx...].starts(with: [0xEF, 0xBB, 0xBF]) {
            idx = utf8.index(idx, offsetBy: 3)
        }
        return idx
    }

    private static func skipHorizontalWhitespace(in utf8: String.UTF8View, index: inout String.Index) {
        while index < utf8.endIndex, utf8[index] == 32 || utf8[index] == 9 {
            index = utf8.index(after: index)
        }
    }

    private static func taskMarkerRange(
        in utf8: String.UTF8View, afterOpenBracket start: String.Index
    ) -> Range<String.Index>? {
        guard start < utf8.endIndex else { return nil }
        let state = utf8[start]
        guard state == 32 || state == 9 || state == 0x78 || state == 0x58 else { return nil }
        let close = utf8.index(after: start)
        guard close < utf8.endIndex, utf8[close] == 0x5D else { return nil } // ']'
        let after = utf8.index(after: close)
        if after == utf8.endIndex || utf8[after] == 32 || utf8[after] == 9 || utf8[after] == 10 || utf8[after] == 13 {
            return start ..< close
        }
        return nil
    }

    private static func consumeListMarker(in utf8: String.UTF8View, index: inout String.Index) -> Bool {
        let byte = utf8[index]
        if byte == 0x2D || byte == 0x2A || byte == 0x2B { // - * +
            index = utf8.index(after: index)
        } else {
            var digits = 0
            while index < utf8.endIndex, utf8[index] >= 0x30, utf8[index] <= 0x39, digits < 10 {
                digits += 1
                index = utf8.index(after: index)
            }
            guard (1 ... 9).contains(digits), index < utf8.endIndex,
                  utf8[index] == 0x2E || utf8[index] == 0x29 else { return false } // . )
            index = utf8.index(after: index)
        }
        return index < utf8.endIndex && (utf8[index] == 32 || utf8[index] == 9)
    }
}

enum CheckboxEditing {
    static func toggle(in text: String, selection: NSRange) -> MarkdownEditResult? {
        let lines = MarkdownTextEditingSupport.lines(overlapping: selection, in: text)
        guard let replacementRange = MarkdownTextEditingSupport.replacementRange(covering: lines) else { return nil }
        let original = MarkdownTextEditingSupport.substring(replacementRange, in: text)
        let replacement = MarkdownTextEditingSupport.joinedLineText(lines, in: text) { toggleLine($0.text) }
        guard replacement != original else { return nil }
        if selection.length == 0 {
            let offset = mappedCursorOffset(
                from: original,
                to: replacement,
                cursorOffset: selection.location - replacementRange.location
            )
            return MarkdownTextEditingSupport.replacement(
                range: replacementRange, string: replacement,
                selection: NSRange(
                    location: max(replacementRange.location, replacementRange.location + offset),
                    length: 0
                )
            )
        }
        return MarkdownTextEditingSupport.replacement(
            range: replacementRange, string: replacement,
            selection: NSRange(
                location: replacementRange.location,
                length: MarkdownTextEditingSupport.utf16Length(replacement)
            )
        )
    }

    private static func toggleLine(_ line: String) -> String {
        if let stateRange = MarkdownEditing.previewCheckboxStateRange(in: line, line: 1) {
            let state = line[stateRange]
            var updated = line
            updated.replaceSubrange(stateRange, with: (state == " " || state == "\t") ? "x" : " ")
            return updated
        }
        guard let item = MarkdownListItem(line) else {
            return MarkdownTextEditingSupport.isBlank(line) ? "- [ ] " : "- [ ] \(line)"
        }
        let storage = line as NSString
        let prefix = storage.substring(with: NSRange(location: 0, length: item.prefixLength))
        return "\(prefix)[ ] \(storage.substring(from: item.prefixLength))"
    }

    private static func mappedCursorOffset(from original: String, to replacement: String, cursorOffset: Int) -> Int {
        let orig = Array(original.utf16)
        let repl = Array(replacement.utf16)
        let clamped = min(max(cursorOffset, 0), orig.count)
        var prefix = 0
        while prefix < min(orig.count, repl.count), orig[prefix] == repl[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < min(orig.count - prefix, repl.count - prefix),
              orig[orig.count - suffix - 1] == repl[repl.count - suffix - 1]
        {
            suffix += 1
        }
        if clamped <= prefix { return clamped }
        if clamped >= orig.count - suffix { return clamped + repl.count - orig.count }
        return repl.count - suffix
    }
}

enum ListEditing {
    static func handleEnter(in text: String, selection: NSRange, fileKind _: FileKind) -> MarkdownEditResult? {
        guard selection.length == 0 else { return nil }
        let line = MarkdownTextEditingSupport.line(containing: selection.location, in: text)
        guard let item = MarkdownListItem(line.text) else { return nil }
        if item.isEmpty {
            let range = NSRange(location: line.range.location, length: item.prefixLength)
            return MarkdownTextEditingSupport.replacement(
                range: range, string: item.indent,
                selection: NSRange(
                    location: line.range.location + MarkdownTextEditingSupport.utf16Length(item.indent),
                    length: 0
                )
            )
        }
        let newline = MarkdownTextEditingSupport.insertedLineTerminator(on: line, in: text)
        let inserted = newline + item.nextMarkerText
        let caret = selection.location + MarkdownTextEditingSupport.utf16Length(inserted)
        guard let orderedNumber = item.orderedNumber else {
            return MarkdownTextEditingSupport.replacement(
                range: selection, string: inserted, selection: NSRange(location: caret, length: 0)
            )
        }
        let tail = renumberFollowingOrderedItems(
            in: text, after: line, indent: item.indent, delimiter: item.orderedDelimiter ?? ".",
            startingAt: orderedNumber + 2
        )
        if tail.range.length == 0 {
            return MarkdownTextEditingSupport.replacement(
                range: selection, string: inserted, selection: NSRange(location: caret, length: 0)
            )
        }
        let afterCursor = MarkdownTextEditingSupport.substring(
            NSRange(location: selection.location, length: line.endLocation - selection.location), in: text
        )
        let replaceRange = NSRange(location: selection.location, length: NSMaxRange(tail.range) - selection.location)
        return MarkdownTextEditingSupport.replacement(
            range: replaceRange, string: inserted + afterCursor + tail.leadingNewline + tail.text,
            selection: NSRange(location: caret, length: 0)
        )
    }

    static func handleTab(in text: String, selection: NSRange, backwards: Bool) -> MarkdownEditResult? {
        guard selection.length == 0 else { return handleBlockTab(in: text, selection: selection, backwards: backwards) }
        let line = MarkdownTextEditingSupport.line(containing: selection.location, in: text)
        guard let item = MarkdownListItem(line.text) else { return nil }
        if backwards {
            let removable = removableIndentLength(item.indent)
            guard removable > 0 else { return nil }
            return MarkdownTextEditingSupport.replacement(
                range: NSRange(location: line.range.location, length: removable), string: "",
                selection: NSRange(location: max(line.range.location, selection.location - removable), length: 0)
            )
        }
        return MarkdownTextEditingSupport.replacement(
            range: NSRange(location: line.range.location, length: 0), string: "    ",
            selection: NSRange(location: selection.location + 4, length: 0)
        )
    }

    /// Outdents by at most one 4-column tab stop (`\t` counts as up to 4 columns).
    private static func removableIndentLength(_ indent: String) -> Int {
        var columns = 0
        var units = 0
        for unit in indent.utf16 {
            let step = unit == 9 ? 4 - (columns % 4) : 1
            if columns + step > 4 { break }
            columns += step
            units += 1
            if columns == 4 { break }
        }
        return units
    }

    private static func handleBlockTab(in text: String, selection: NSRange, backwards: Bool) -> MarkdownEditResult? {
        let lines = MarkdownTextEditingSupport.lines(overlapping: selection, in: text)
        guard let replacementRange = MarkdownTextEditingSupport.replacementRange(covering: lines) else { return nil }
        var didChange = false
        let replacement = MarkdownTextEditingSupport.joinedLineText(lines, in: text) { line in
            guard let item = MarkdownListItem(line.text) else { return line.text }
            if backwards {
                let removable = removableIndentLength(item.indent)
                guard removable > 0 else { return line.text }
                didChange = true
                return (line.text as NSString).substring(from: removable)
            }
            didChange = true
            return "    \(line.text)"
        }
        guard didChange else { return nil }
        return MarkdownTextEditingSupport.replacement(
            range: replacementRange, string: replacement,
            selection: NSRange(
                location: replacementRange.location,
                length: MarkdownTextEditingSupport.utf16Length(replacement)
            )
        )
    }

    private struct RenumberTail {
        let range: NSRange
        let leadingNewline: String
        let text: String
    }

    private static func renumberFollowingOrderedItems(
        in text: String, after line: MarkdownLine, indent: String, delimiter: String, startingAt number: Int
    ) -> RenumberTail {
        let storage = text as NSString
        guard line.terminatorRange.length > 0 else {
            return RenumberTail(range: NSRange(location: line.fullEndLocation, length: 0), leadingNewline: "", text: "")
        }
        var cursor = line.fullEndLocation
        var nextNumber = number
        var rewritten = ""
        var blockEnd = cursor
        while cursor < storage.length {
            let nextLine = MarkdownTextEditingSupport.line(containing: cursor, in: storage)
            guard let item = MarkdownListItem(nextLine.text),
                  item.indent == indent, item.orderedNumber != nil, item.orderedDelimiter == delimiter
            else { break }
            let checkbox = item.hasCheckbox ? "[\(String(item.checkboxState ?? " "))] " : ""
            let contentRange = NSRange(
                location: nextLine.range.location + item.prefixLength,
                length: nextLine.range.length - item.prefixLength
            )
            rewritten += "\(indent)\(nextNumber)\(delimiter) \(checkbox)" + storage.substring(with: contentRange)
            if nextLine.terminatorRange.length > 0 { rewritten += storage.substring(with: nextLine.terminatorRange) }
            blockEnd = nextLine.fullEndLocation
            cursor = nextLine.fullEndLocation
            nextNumber += 1
        }
        guard blockEnd > line.fullEndLocation else {
            return RenumberTail(range: NSRange(location: line.fullEndLocation, length: 0), leadingNewline: "", text: "")
        }
        return RenumberTail(
            range: NSRange(location: line.fullEndLocation, length: blockEnd - line.fullEndLocation),
            leadingNewline: storage.substring(with: line.terminatorRange),
            text: rewritten
        )
    }
}

struct MarkdownListItem {
    static let maximumOrderedMarkerDigits = 9

    let indent: String
    let marker: String
    let orderedNumber: Int?
    let orderedDelimiter: String?
    let hasCheckbox: Bool
    let checkboxState: Character?
    let prefixLength: Int
    let content: String

    init?(_ line: String) {
        let units = Array(line.utf16)
        var idx = Self.skipSpaces(in: units, from: 0)
        let indentLength = idx
        guard let parsedMarker = Self.parseMarker(in: units, index: &idx) else { return nil }
        let spacesStart = idx
        idx = Self.skipSpaces(in: units, from: idx)
        guard idx > spacesStart else { return nil }
        let checkbox = Self.parseCheckbox(in: units, index: &idx)
        indent = String(decoding: units[0 ..< indentLength], as: UTF16.self)
        marker = parsedMarker.marker
        orderedNumber = parsedMarker.number
        orderedDelimiter = parsedMarker.delimiter
        hasCheckbox = checkbox != nil
        checkboxState = checkbox
        prefixLength = idx
        content = String(decoding: units[idx...], as: UTF16.self)
    }

    private struct ParsedMarker { let marker: String; let number: Int?; let delimiter: String? }

    private static func skipSpaces(in units: [UInt16], from start: Int) -> Int {
        var idx = start
        while idx < units.count, units[idx] == 32 || units[idx] == 9 {
            idx += 1
        }
        return idx
    }

    private static func parseMarker(in units: [UInt16], index idx: inout Int) -> ParsedMarker? {
        guard idx < units.count else { return nil }
        if units[idx] == 45 || units[idx] == 42 || units[idx] == 43 {
            let marker = String(UnicodeScalar(units[idx])!)
            idx += 1
            return ParsedMarker(marker: marker, number: nil, delimiter: nil)
        }
        guard units[idx] >= 48, units[idx] <= 57 else { return nil }
        let numStart = idx
        while idx < units.count, units[idx] >= 48, units[idx] <= 57 {
            idx += 1
        }
        guard idx - numStart <= maximumOrderedMarkerDigits, idx < units.count,
              units[idx] == 46 || units[idx] == 41 else { return nil }
        let numText = String(decoding: units[numStart ..< idx], as: UTF16.self)
        let delim = String(UnicodeScalar(units[idx])!)
        idx += 1
        return ParsedMarker(marker: numText + delim, number: Int(numText), delimiter: delim)
    }

    private static func parseCheckbox(in units: [UInt16], index idx: inout Int) -> Character? {
        guard idx + 2 < units.count, units[idx] == 91, units[idx + 2] == 93,
              units[idx + 1] == 32 || units[idx + 1] == 9 || units[idx + 1] == 120 || units[idx + 1] == 88
        else { return nil }
        let after = idx + 3
        guard after == units.count || units[after] == 32 || units[after] == 9 else { return nil }
        let state = Character(UnicodeScalar(units[idx + 1])!)
        idx = skipSpaces(in: units, from: after)
        return state
    }

    var isEmpty: Bool {
        MarkdownTextEditingSupport.isBlank(content)
    }

    var nextMarkerText: String {
        if let orderedNumber, let orderedDelimiter {
            return "\(indent)\(orderedNumber + 1)\(orderedDelimiter) \(hasCheckbox ? "[ ] " : "")"
        }
        return hasCheckbox ? "\(indent)\(marker) [ ] " : "\(indent)\(marker) "
    }
}
