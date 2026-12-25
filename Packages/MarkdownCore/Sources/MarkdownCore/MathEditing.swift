import Foundation

enum MathInsertionVerdict: Equatable {
    case allowed
    case refused
    case existingFormula(inner: NSRange)
}

/// Pure logic for Format ▸ Insert Inline Math / Insert Display Math.
enum MathEditing {
    private static let dollar: unichar = 0x24
    private static let backslash: unichar = 0x5C

    static func insertInlineMath(in text: String, selection: NSRange, fileKind: FileKind) -> MarkdownEditResult? {
        let storage = text as NSString
        let selection = MarkdownTextEditingSupport.clamped(selection, to: text)
        switch MathInsertionContext.evaluate(
            in: text,
            storage: storage,
            selection: selection,
            fileKind: fileKind,
            display: false
        ) {
        case .refused: return nil
        case let .existingFormula(inner): return selectionOnly(inner, at: selection.location)
        case .allowed: break
        }
        guard !touchesDollarOrEscape(selection, in: storage) else { return nil }
        guard selection.length > 0 else {
            return MarkdownTextEditingSupport.replacement(
                range: selection, string: "$x$", selection: NSRange(location: selection.location + 1, length: 1)
            )
        }
        let selected = storage.substring(with: selection)
        guard !selected.contains("\n"), !selected.contains("\r"), !selected.contains("$"),
              !isEscaped(at: NSMaxRange(selection), in: storage)
        else { return nil }
        return MarkdownTextEditingSupport.replacement(
            range: selection, string: "$\(selected)$",
            selection: NSRange(location: selection.location + 1, length: selection.length)
        )
    }

    static func insertDisplayMath(in text: String, selection: NSRange, fileKind: FileKind) -> MarkdownEditResult? {
        let storage = text as NSString
        let selection = MarkdownTextEditingSupport.clamped(selection, to: text)
        switch MathInsertionContext.evaluate(
            in: text,
            storage: storage,
            selection: selection,
            fileKind: fileKind,
            display: true
        ) {
        case .refused: return nil
        case let .existingFormula(inner): return selectionOnly(inner, at: selection.location)
        case .allowed: break
        }
        let selected = storage.substring(with: selection)
        guard !selected.contains("$$") else { return nil }
        let insertionRange: NSRange
        if selection.length == 0 {
            let line = MarkdownTextEditingSupport.line(containing: selection.location, in: storage)
            insertionRange = MarkdownTextEditingSupport.isBlank(line.text) ? line.range : selection
        } else {
            insertionRange = selection
        }
        let trimmed = selected.trimmingCharacters(in: .newlines)
        let inner = trimmed.isEmpty ? "x" : trimmed
        let prefix = paragraphBreaks(
            existing: lineBreakCount(before: insertionRange.location, in: storage),
            needed: insertionRange.location > 0
        )
        let suffix = paragraphBreaks(
            existing: lineBreakCount(after: NSMaxRange(insertionRange), in: storage),
            needed: NSMaxRange(insertionRange) < storage.length
        )
        let replacement = "\(prefix)$$\n\(inner)\n$$\(suffix)"
        let innerStart = insertionRange.location + MarkdownTextEditingSupport.utf16Length(prefix) + 3
        return MarkdownTextEditingSupport.replacement(
            range: insertionRange, string: replacement,
            selection: NSRange(location: innerStart, length: MarkdownTextEditingSupport.utf16Length(inner))
        )
    }

    private static func touchesDollarOrEscape(_ range: NSRange, in storage: NSString) -> Bool {
        let end = NSMaxRange(range)
        if end < storage.length, storage.character(at: end) == dollar { return true }
        guard range.location > 0 else { return false }
        let prev = storage.character(at: range.location - 1)
        if prev == dollar { return !isEscaped(at: range.location - 1, in: storage) }
        return isEscaped(at: range.location, in: storage)
    }

    private static func isEscaped(at location: Int, in storage: NSString) -> Bool {
        var count = 0; var index = location
        while index > 0, storage.character(at: index - 1) == backslash {
            count += 1; index -= 1
        }
        return count % 2 == 1
    }

    private static func selectionOnly(_ selection: NSRange, at location: Int) -> MarkdownEditResult {
        MarkdownTextEditingSupport.replacement(
            range: NSRange(location: location, length: 0),
            string: "",
            selection: selection
        )
    }

    private static func paragraphBreaks(existing: Int, needed: Bool) -> String {
        guard needed else { return "" }
        return existing == 0 ? "\n\n" : (existing == 1 ? "\n" : "")
    }

    private static func lineBreakCount(before location: Int, in storage: NSString) -> Int {
        var count = 0
        var index = location
        while index > 0 {
            let unit = storage.character(at: index - 1)
            if unit == 10, index >= 2, storage.character(at: index - 2) == 13 {
                index -= 2
            } else if unit == 10 || unit == 13 {
                index -= 1
            } else {
                break
            }
            count += 1
        }
        return count
    }

    private static func lineBreakCount(after location: Int, in storage: NSString) -> Int {
        var count = 0
        var index = location
        while index < storage.length {
            let unit = storage.character(at: index)
            if unit == 13, index + 1 < storage.length, storage.character(at: index + 1) == 10 {
                index += 2
            } else if unit == 10 || unit == 13 {
                index += 1
            } else {
                break
            }
            count += 1
        }
        return count
    }
}

/// Conservative line-level context guard for inline/display math insertion.
enum MathInsertionContext {
    private static let backtick: unichar = 0x60
    private static let tilde: unichar = 0x7E
    private static let dollar: unichar = 0x24
    private static let backslash: unichar = 0x5C

    static func evaluate(in text: String, selection: NSRange, fileKind: FileKind,
                         display: Bool) -> MathInsertionVerdict
    {
        evaluate(in: text, storage: text as NSString, selection: selection, fileKind: fileKind, display: display)
    }

    static func evaluate(
        in text: String, storage: NSString, selection: NSRange, fileKind: FileKind, display: Bool
    ) -> MathInsertionVerdict {
        let selection = MarkdownTextEditingSupport.clamped(selection, to: text)
        if let verdict = blockVerdict(
            in: text,
            storage: storage,
            start: selection.location,
            end: NSMaxRange(selection)
        ) {
            return verdict
        }
        let lines = MarkdownTextEditingSupport.lines(overlapping: selection, in: storage)
        if fileKind == .mdx, lines.contains(where: { $0.text.hasPrefix("import ") || $0.text.hasPrefix("export ") }) {
            return .refused
        }
        for line in lines {
            if let verdict = inlineVerdict(in: line, selection: selection) { return verdict }
        }
        if display, !allowsDisplayMath(on: lines) { return .refused }
        return .allowed
    }

    private enum RegionKind { case fence(marker: unichar, length: Int), dollarBlock }
    private struct OpenRegion { let kind: RegionKind; let isFormula: Bool; let start: Int; let innerStart: Int }

    private static func blockVerdict(in text: String, storage: NSString, start: Int,
                                     end: Int) -> MathInsertionVerdict?
    {
        var next: MarkdownLine? = MarkdownTextEditingSupport.line(containing: 0, in: storage)
        if let fm = MarkdownFenceScanner.frontmatter(in: text) {
            let closing = MarkdownTextEditingSupport.line(containing: NSMaxRange(fm.contentRange), in: storage)
            if start <= closing.endLocation { return .refused }
            next = closing.fullEndLocation > closing.endLocation
                ? MarkdownTextEditingSupport.line(containing: closing.fullEndLocation, in: storage) : nil
        }
        var openRegion: OpenRegion?
        var prevContentEnd = 0
        while let line = next {
            if let region = openRegion {
                if closes(region, line: line) {
                    let outer = NSRange(location: region.start, length: line.endLocation - region.start)
                    let inner = NSRange(location: region.innerStart, length: max(0, prevContentEnd - region.innerStart))
                    if start <= NSMaxRange(outer), end >= outer.location {
                        let contained = start >= outer.location && end <= NSMaxRange(outer)
                        return contained && region.isFormula ? .existingFormula(inner: inner) : .refused
                    }
                    openRegion = nil
                } else {
                    prevContentEnd = line.endLocation
                }
            } else {
                if line.range.location > end { return nil }
                if let opened = opener(for: line) {
                    openRegion = opened
                    prevContentEnd = line.fullEndLocation
                }
            }
            next = line.fullEndLocation > line.endLocation
                ? MarkdownTextEditingSupport.line(containing: line.fullEndLocation, in: storage) : nil
        }
        if let region = openRegion, end >= region.start { return .refused }
        return nil
    }

    private static func opener(for line: MarkdownLine) -> OpenRegion? {
        let units = Array(line.text.utf16)
        let indent = leadingSpaces(units)
        guard indent <= 3, indent < units.count else { return nil }
        let marker = units[indent]
        if marker == backtick || marker == tilde {
            let run = runLength(units, at: indent, of: marker)
            guard run >= 3 else { return nil }
            let info = String(decoding: units[(indent + run)...], as: UTF16.self).trimmingCharacters(in: .whitespaces)
            if marker == backtick, info.contains("`") { return nil }
            let word = info.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
            return OpenRegion(
                kind: .fence(marker: marker, length: run), isFormula: word.lowercased() == "math",
                start: line.range.location, innerStart: line.fullEndLocation
            )
        }
        if isDollarBlockLine(units) {
            return OpenRegion(
                kind: .dollarBlock,
                isFormula: true,
                start: line.range.location,
                innerStart: line.fullEndLocation
            )
        }
        return nil
    }

    private static func closes(_ region: OpenRegion, line: MarkdownLine) -> Bool {
        let units = Array(line.text.utf16)
        switch region.kind {
        case .dollarBlock: return isDollarBlockLine(units)
        case let .fence(marker, length):
            let indent = leadingSpaces(units)
            guard indent <= 3, indent < units.count, units[indent] == marker else { return false }
            let run = runLength(units, at: indent, of: marker)
            return run >= length && units[(indent + run)...].allSatisfy { $0 == 32 || $0 == 9 }
        }
    }

    private static func isDollarBlockLine(_ units: [unichar]) -> Bool {
        let indent = leadingSpaces(units)
        guard indent <= 3 else { return false }
        return String(decoding: units[indent...], as: UTF16.self).trimmingCharacters(in: .whitespaces) == "$$"
    }

    private static func inlineVerdict(in line: MarkdownLine, selection: NSRange) -> MathInsertionVerdict? {
        let units = Array(line.text.utf16)
        let base = line.range.location
        var index = 0
        while index < units.count {
            let unit = units[index]
            if unit == backslash { index += 2; continue }
            guard unit == backtick || unit == dollar else { index += 1; continue }
            let run = runLength(units, at: index, of: unit)
            guard let close = closingRun(in: units, from: index + run, length: run, of: unit),
                  close > index + run
            else {
                index += run; continue
            }
            let outer = NSRange(location: base + index, length: close + run - index)
            let intersects = selection.length > 0
                ? selection.location < NSMaxRange(outer) && NSMaxRange(selection) > outer.location
                : selection.location > outer.location && selection.location < NSMaxRange(outer)
            if intersects {
                let contained = selection.location >= outer.location && NSMaxRange(selection) <= NSMaxRange(outer)
                guard unit == dollar, contained else { return .refused }
                return .existingFormula(inner: NSRange(location: base + index + run, length: close - index - run))
            }
            index = close + run
        }
        return nil
    }

    private static func closingRun(in units: [unichar], from start: Int, length: Int, of marker: unichar) -> Int? {
        var index = start
        while index < units.count {
            if marker == dollar, units[index] == backslash {
                index += 2
            } else if units[index] == marker {
                let run = runLength(units, at: index, of: marker)
                if run == length { return index }
                index += run
            } else {
                index += 1
            }
        }
        return nil
    }

    private static func allowsDisplayMath(on lines: [MarkdownLine]) -> Bool {
        var sawContent = false; var sawGap = false
        for line in lines {
            if MarkdownTextEditingSupport.isBlank(line.text) {
                if sawContent { sawGap = true }
                continue
            }
            if sawGap || startsBlockConstruct(line.text) { return false }
            sawContent = true
        }
        return true
    }

    private static func startsBlockConstruct(_ line: String) -> Bool {
        let units = Array(line.utf16)
        let indent = leadingSpaces(units)
        guard indent <= 3, indent < units.count else { return false }
        let first = units[indent]
        if first == 0x3E || first == 0x23 || first == 0x7C { return true }
        if first == 0x2D || first == 0x2A || first == 0x2B {
            return indent + 1 < units.count && (units[indent + 1] == 32 || units[indent + 1] == 9)
        }
        var digits = 0
        while indent + digits < units.count, (0x30 ... 0x39).contains(units[indent + digits]) {
            digits += 1
        }
        let after = indent + digits
        guard (1 ... 9).contains(digits), after + 1 < units.count else { return false }
        return (units[after] == 0x2E || units[after] == 0x29) && (units[after + 1] == 32 || units[after + 1] == 9)
    }

    private static func leadingSpaces(_ units: [unichar]) -> Int {
        var count = 0
        while count < units.count, units[count] == 32 {
            count += 1
        }
        return count
    }

    private static func runLength(_ units: [unichar], at index: Int, of marker: unichar) -> Int {
        var length = 0
        while index + length < units.count, units[index + length] == marker {
            length += 1
        }
        return length
    }
}
