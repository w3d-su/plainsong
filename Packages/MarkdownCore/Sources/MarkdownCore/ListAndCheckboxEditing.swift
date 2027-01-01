import Foundation

private typealias Edit = MarkdownTextEditingSupport

public extension MarkdownEditing {
    /// The state character in a task on the preview's one-based source line (LF/CR/CRLF, raw UTF-8).
    static func previewCheckboxStateRange(in text: String, line: Int) -> Range<String.Index>? {
        guard line > 0 else { return nil }
        let utf8 = text.utf8
        var idx = utf8.startIndex
        for _ in 1 ..< line {
            guard let nl = utf8[idx...].firstIndex(where: { $0 == 10 || $0 == 13 }) else { return nil }
            let next = utf8.index(after: nl)
            idx = (utf8[nl] == 13 && next < utf8.endIndex && utf8[next] == 10) ? utf8.index(after: next) : next
        }
        if line == 1, utf8[idx...].starts(with: [0xEF, 0xBB, 0xBF]) { idx = utf8.index(idx, offsetBy: 3) }
        while idx < utf8.endIndex {
            idx = utf8[idx...].firstIndex { $0 != 32 && $0 != 9 } ?? utf8.endIndex
            guard idx < utf8.endIndex else { return nil }
            if utf8[idx] == 0x3E {
                idx = utf8.index(after: idx)
                continue
            }
            guard consumeListMarker(in: utf8, index: &idx) else { return nil }
            idx = utf8[idx...].firstIndex { $0 != 32 && $0 != 9 } ?? utf8.endIndex
            if idx < utf8.endIndex, utf8[idx] == 0x5B { return taskStateRange(in: utf8, after: utf8.index(after: idx)) }
        }
        return nil
    }

    private static func taskStateRange(in utf8: String.UTF8View, after start: String.Index) -> Range<String.Index>? {
        guard start < utf8.endIndex, [32, 9, 0x78, 0x58].contains(utf8[start]) else { return nil }
        let close = utf8.index(after: start)
        guard close < utf8.endIndex, utf8[close] == 0x5D else { return nil }
        let after = utf8.index(after: close)
        return after == utf8.endIndex || [32, 9, 10, 13].contains(utf8[after]) ? start ..< close : nil
    }

    private static func consumeListMarker(in utf8: String.UTF8View, index: inout String.Index) -> Bool {
        if [0x2D, 0x2A, 0x2B].contains(utf8[index]) {
            index = utf8.index(after: index)
        } else {
            var digits = 0
            while index < utf8.endIndex, (0x30 ... 0x39).contains(utf8[index]), digits < 10 {
                digits += 1
                index = utf8.index(after: index)
            }
            guard (1 ... 9).contains(digits), index < utf8.endIndex,
                  utf8[index] == 0x2E || utf8[index] == 0x29 else { return false }
            index = utf8.index(after: index)
        }
        return index < utf8.endIndex && (utf8[index] == 32 || utf8[index] == 9)
    }
}

enum CheckboxEditing {
    static func toggle(in text: String, selection: NSRange) -> MarkdownEditResult? {
        let lines = Edit.lines(overlapping: selection, in: text as NSString)
        guard let range = Edit.replacementRange(covering: lines) else { return nil }
        let original = (text as NSString).substring(with: range)
        let replacement = Edit.joinedLineText(lines, in: text) { line in
            if let stateRange = MarkdownEditing.previewCheckboxStateRange(in: line.text, line: 1) {
                var updated = line.text
                updated.replaceSubrange(
                    stateRange,
                    with: (line.text[stateRange] == " " || line.text[stateRange] == "\t") ? "x" : " "
                )
                return updated
            }
            guard let item = MarkdownListItem(line.text)
            else { return Edit.isBlank(line.text) ? "- [ ] " : "- [ ] \(line.text)" }
            let storage = line.text as NSString
            return "\(storage.substring(to: item.prefixLength))[ ] \(storage.substring(from: item.prefixLength))"
        }
        guard replacement != original else { return nil }
        if selection.length > 0 {
            return MarkdownEditResult(
                range,
                replacement,
                sel: NSRange(range.location, (replacement as NSString).length)
            )
        }
        let orig = Array(original.utf16), repl = Array(replacement.utf16)
        let clamped = min(max(selection.location - range.location, 0), orig.count)
        let prefix = zip(orig, repl).prefix { $0 == $1 }.count
        let suffix = zip(orig[prefix...].reversed(), repl[prefix...].reversed()).prefix { $0 == $1 }.count
        let offset = clamped <= prefix
            ? clamped
            : (clamped >= orig.count - suffix ? clamped + repl.count - orig.count : repl.count - suffix)
        return MarkdownEditResult(range, replacement, sel: NSRange(max(range.location, range.location + offset), 0))
    }
}

enum ListEditing {
    static func handleEnter(in text: String, selection: NSRange, fileKind _: FileKind) -> MarkdownEditResult? {
        guard selection.length == 0 else { return nil }
        let line = Edit.line(containing: selection.location, in: text)
        // Between the halves of a CRLF pair the caret is past the line's text.
        guard selection.location <= line.endLocation else { return nil }
        // Before or inside the marker, an inserted marker would land in front of the existing one
        // (`- - item`). Inside fenced code, at any indentation, the line is code such as a diff.
        guard let item = MarkdownListItem(line.text), selection.location >= line.range.location + item.contentStart,
              MarkdownFenceScanner.openFence(in: text, before: line.range.location, indentation: .anyWhitespace) == nil
        else { return nil }
        if Edit.isBlank(item.content) {
            return MarkdownEditResult(
                line.range.location,
                item.prefixLength,
                item.indent,
                sel: line.range.location + (item.indent as NSString).length
            )
        }
        let inserted = Edit.insertedLineTerminator(on: line, in: text) + item.nextMarkerText
        let caret = selection.location + (inserted as NSString).length
        guard let num = item.orderedNumber,
              let tail = renumberTail(
                  in: text,
                  after: line,
                  indent: item.indent,
                  delim: item.orderedDelimiter ?? ".",
                  from: num + 2
              )
        else { return MarkdownEditResult(selection, inserted, sel: NSRange(caret, 0)) }
        let storage = text as NSString
        let afterCursor = storage.slice(selection.location, line.endLocation - selection.location)
        return MarkdownEditResult(
            selection.location, NSMaxRange(tail.range) - selection.location,
            inserted + afterCursor + storage.substring(with: line.terminatorRange) + tail.text, sel: caret
        )
    }

    static func handleTab(in text: String, selection: NSRange, backwards: Bool) -> MarkdownEditResult? {
        if selection.length == 0 {
            let line = Edit.line(containing: selection.location, in: text)
            guard let item = MarkdownListItem(line.text) else { return nil }
            if !backwards { return MarkdownEditResult(line.range.location, 0, "    ", sel: selection.location + 4) }
            let rem = removableIndentLength(item.indent)
            guard rem > 0 else { return nil }
            return MarkdownEditResult(
                line.range.location,
                rem,
                "",
                sel: max(line.range.location, selection.location - rem)
            )
        }
        let lines = Edit.lines(overlapping: selection, in: text as NSString)
        guard let range = Edit.replacementRange(covering: lines) else { return nil }
        var changed = false
        let replacement = Edit.joinedLineText(lines, in: text) { line in
            guard let item = MarkdownListItem(line.text) else { return line.text }
            if !backwards {
                changed = true
                return "    \(line.text)"
            }
            let rem = removableIndentLength(item.indent)
            guard rem > 0 else { return line.text }
            changed = true
            return (line.text as NSString).substring(from: rem)
        }
        return changed ? MarkdownEditResult(
            range,
            replacement,
            sel: NSRange(range.location, (replacement as NSString).length)
        ) : nil
    }

    private static func removableIndentLength(_ indent: String) -> Int {
        var cols = 0, units = 0
        for unit in indent.utf16 {
            let step = unit == 9 ? 4 - (cols % 4) : 1
            if cols + step > 4 { break }
            cols += step
            units += 1
            if cols == 4 { break }
        }
        return units
    }

    private static func renumberTail(
        in text: String, after line: MarkdownLine, indent: String, delim: String, from number: Int
    ) -> (range: NSRange, text: String)? {
        guard line.terminatorRange.length > 0 else { return nil }
        let storage = text as NSString
        var cur = line.fullEndLocation, nextNum = number, out = "", blockEnd = cur
        while cur < storage.length {
            let nextLine = Edit.line(containing: cur, in: storage)
            guard let item = MarkdownListItem(nextLine.text),
                  item.indent == indent, item.orderedNumber != nil, item.orderedDelimiter == delim else { break }
            let box = item.hasCheckbox ? "[\(String(item.checkboxState ?? " "))] " : ""
            out += "\(indent)\(nextNum)\(delim) \(box)"
                + storage.slice(nextLine.range.location + item.prefixLength, nextLine.range.length - item.prefixLength)
                + (nextLine.terminatorRange.length > 0 ? storage.substring(with: nextLine.terminatorRange) : "")
            blockEnd = nextLine.fullEndLocation
            cur = nextLine.fullEndLocation
            nextNum += 1
        }
        return blockEnd > line.fullEndLocation
            ? (NSRange(line.fullEndLocation, blockEnd - line.fullEndLocation), out)
            : nil
    }
}

struct MarkdownListItem {
    let indent: String, marker: String, orderedNumber: Int?, orderedDelimiter: String?
    let hasCheckbox: Bool, checkboxState: Character?, prefixLength: Int, content: String
    /// The end of the marker, or of the checkbox when there is one; `prefixLength` adds the whitespace after it.
    let contentStart: Int

    init?(_ line: String) {
        let units = Array(line.utf16)
        var idx = units.skipSpaces(from: 0, to: units.count), indentLen = idx
        guard idx < units.count else { return nil }
        if [45, 42, 43].contains(units[idx]) {
            marker = String(UnicodeScalar(units[idx])!)
            orderedNumber = nil
            orderedDelimiter = nil
            idx += 1
        } else {
            let numStart = idx
            idx = units[idx...].firstIndex { !$0.isASCIIDigit } ?? units.count
            guard (1 ... 9).contains(idx - numStart), idx < units.count,
                  units[idx] == 46 || units[idx] == 41 else { return nil }
            let numText = String(decoding: units[numStart ..< idx], as: UTF16.self),
                delim = String(UnicodeScalar(units[idx])!)
            marker = numText + delim
            orderedNumber = Int(numText)
            orderedDelimiter = delim
            idx += 1
        }
        let spacesStart = idx
        idx = units.skipSpaces(from: idx, to: units.count)
        guard idx > spacesStart else { return nil }
        if idx + 2 < units.count, units[idx] == 91, units[idx + 2] == 93,
           units[idx + 1].isSpaceOrTab || units[idx + 1].asciiLowercased == 0x78,
           idx + 3 == units.count || units[idx + 3].isSpaceOrTab
        {
            hasCheckbox = true
            checkboxState = Character(UnicodeScalar(units[idx + 1])!)
            contentStart = idx + 3
            idx = units.skipSpaces(from: idx + 3, to: units.count)
        } else {
            hasCheckbox = false
            checkboxState = nil
            contentStart = spacesStart
        }
        indent = String(decoding: units[0 ..< indentLen], as: UTF16.self)
        prefixLength = idx
        content = String(decoding: units[idx...], as: UTF16.self)
    }

    var nextMarkerText: String {
        let box = hasCheckbox ? "[ ] " : ""
        if let num = orderedNumber, let delim = orderedDelimiter { return "\(indent)\(num + 1)\(delim) \(box)" }
        return "\(indent)\(marker) \(box)"
    }
}
