import Foundation

private typealias Edit = MarkdownTextEditingSupport

/// Outcome of the conservative context guard for the math insertion commands.
enum MathInsertionVerdict: Equatable { case allowed, refused, existingFormula(inner: NSRange) }

/// Pure logic for Format ▸ Insert Inline Math / Insert Display Math.
enum MathEditing {
    static func insertInlineMath(in text: String, selection: NSRange, fileKind: FileKind) -> MarkdownEditResult? {
        let storage = text as NSString, sel = Edit.clamped(selection, to: text)
        switch MathInsertionContext.evaluate(
            in: text,
            storage: storage,
            selection: sel,
            fileKind: fileKind,
            display: false
        ) {
        case .refused: return nil
        case let .existingFormula(inner): return MarkdownEditResult(NSRange(sel.location, 0), "", sel: inner)
        case .allowed: break
        }
        guard !touchesDollarOrEscape(sel, in: storage) else { return nil }
        guard sel.length > 0 else { return MarkdownEditResult(sel, "$x$", sel: NSRange(sel.location + 1, 1)) }
        let selected = storage.substring(with: sel)
        // UTF-8 units: a `$` or line break can hide inside a grapheme cluster.
        guard !selected.utf8.contains(where: { $0 == 0x0A || $0 == 0x0D || $0 == 0x24 }),
              !isEscaped(at: NSMaxRange(sel), in: storage) else { return nil }
        return MarkdownEditResult(sel, "$\(selected)$", sel: NSRange(sel.location + 1, sel.length))
    }

    static func insertDisplayMath(in text: String, selection: NSRange, fileKind: FileKind) -> MarkdownEditResult? {
        let storage = text as NSString, sel = Edit.clamped(selection, to: text)
        switch MathInsertionContext.evaluate(
            in: text,
            storage: storage,
            selection: sel,
            fileKind: fileKind,
            display: true
        ) {
        case .refused: return nil
        case let .existingFormula(inner): return MarkdownEditResult(NSRange(sel.location, 0), "", sel: inner)
        case .allowed: break
        }
        let selected = storage.substring(with: sel)
        guard storage.range(of: "$$", options: .literal, range: sel).location == NSNotFound else { return nil }
        var range = sel
        if sel.length == 0 {
            let line = Edit.line(containing: sel.location, in: storage)
            if Edit.isBlank(line.text) { range = line.range }
        }
        let trimmed = selected.trimmingCharacters(in: .newlines), inner = trimmed.isEmpty ? "x" : trimmed
        let prefix = paragraphPadding(adjacentTo: range.location, in: storage, before: true)
        let suffix = paragraphPadding(adjacentTo: NSMaxRange(range), in: storage, before: false)
        return MarkdownEditResult(
            range, "\(prefix)$$\n\(inner)\n$$\(suffix)",
            sel: NSRange(range.location + (prefix as NSString).length + 3, (inner as NSString).length)
        )
    }

    private static func touchesDollarOrEscape(_ range: NSRange, in storage: NSString) -> Bool {
        let end = NSMaxRange(range)
        if end < storage.length, storage.character(at: end) == 0x24 { return true }
        guard range.location > 0 else { return false }
        return storage.character(at: range.location - 1) == 0x24
            ? !isEscaped(at: range.location - 1, in: storage) : isEscaped(at: range.location, in: storage)
    }

    /// Odd run of backslashes immediately before `location`.
    private static func isEscaped(at loc: Int, in storage: NSString) -> Bool {
        var count = 0, idx = loc
        while idx > 0, storage.character(at: idx - 1) == 0x5C {
            count += 1
            idx -= 1
        }
        return count % 2 == 1
    }

    /// A $$ block needs a paragraph break on each side. Reads only the terminators already adjacent
    /// (CRLF counts once) and supplies the missing ones.
    private static func paragraphPadding(adjacentTo loc: Int, in storage: NSString, before: Bool) -> String {
        func unit(_ distance: Int) -> unichar? {
            let idx = before ? loc - 1 - distance : loc + distance
            return idx >= 0 && idx < storage.length ? storage.character(at: idx) : nil
        }
        guard let adjacent = unit(0) else { return "" }
        guard adjacent == 10 || adjacent == 13 else { return "\n\n" }
        let second = unit(1)
        let next = (before ? adjacent == 10 && second == 13 : adjacent == 13 && second == 10) ? unit(2) : second
        return next == 10 || next == 13 ? "" : "\n"
    }
}

/// Conservative line-level context guard for inline/display math insertion.
enum MathInsertionContext {
    private struct OpenRegion { let marker: UInt16, length: Int, isFormula: Bool, start: Int, innerStart: Int }

    static func evaluate(
        in text: String, storage: NSString? = nil, selection: NSRange, fileKind: FileKind, display: Bool
    ) -> MathInsertionVerdict {
        let storage = storage ?? (text as NSString), sel = Edit.clamped(selection, to: text)
        let blocks = MarkdownFenceScanner.withScanUnits(of: text) {
            blockVerdict(in: $0, text: text, storage: storage, start: sel.location, end: NSMaxRange(sel))
        }
        if let blocks { return blocks }
        let lines = Edit.lines(overlapping: sel, in: storage)
        if fileKind == .mdx, lines.contains(where: { $0.text.hasPrefix("import ") || $0.text.hasPrefix("export ") }) {
            return .refused
        }
        for line in lines {
            if let verdict = inlineVerdict(in: line, selection: sel) { return verdict }
        }
        return display && !allowsDisplayMath(on: lines) ? .refused : .allowed
    }

    /// One source line holding a run of two or more `$`, backticks or tildes.
    private struct BlockLine {
        let range: Range<Int>, run: Range<Int>, symbol: UInt16
        var remainder: Range<Int> {
            run.upperBound ..< range.upperBound
        }

        init(at marker: Int, in units: MarkdownFenceScanUnits) {
            var start = marker, runEnd = marker + 2
            while start > 0, units[start - 1] != 10, units[start - 1] != 13 {
                start -= 1
            }
            symbol = units[marker]
            while runEnd < units.count, units[runEnd] == symbol {
                runEnd += 1
            }
            var end = runEnd
            while end < units.count, units[end] != 10, units[end] != 13 {
                end += 1
            }
            range = start ..< end
            run = marker ..< runEnd
        }

        /// A fence takes at most three spaces of indentation; `$$` must stand alone on its line.
        func isBlockMarker(in units: MarkdownFenceScanUnits, text: String) -> Bool {
            let indent = range.lowerBound ..< run.lowerBound
            guard symbol == 0x24 else {
                return run.count >= 3 && indent.count <= 3 && indent.allSatisfy { units[$0] == 32 }
            }
            guard run.count == 2, indent.count < 4 || indent.prefix(4).contains(where: { units[$0] != 32 })
            else { return false }
            var needsUnicodeCheck = false
            for idx in range where !run.contains(idx) && !units[idx].isSpaceOrTab {
                if units[idx] < 0x80 { return false }
                needsUnicodeCheck = true
            }
            return !needsUnicodeCheck || trimmed(range, in: units, text: text) == "$$"
        }

        func isFormula(in units: MarkdownFenceScanUnits, text: String) -> Bool {
            symbol == 0x24 || trimmed(remainder, in: units, text: text)
                .split(whereSeparator: { $0 == " " || $0 == "\t" }).first?.lowercased() == "math"
        }

        private func trimmed(_ part: Range<Int>, in units: MarkdownFenceScanUnits, text: String) -> String {
            let start = units.stringIndex(at: part.lowerBound, in: text)
            let end = units.stringIndex(at: part.upperBound, in: text)
            return String(decoding: text.utf16[start ..< end], as: UTF16.self).trimmingCharacters(in: .whitespaces)
        }
    }

    /// Refuses the frontmatter and fenced code, and finds a `$$` block or `math` fence around the
    /// selection. Searches for marker runs, so ordinary text costs a `memchr` pass.
    private static func blockVerdict(
        in units: MarkdownFenceScanUnits, text: String, storage: NSString, start: Int, end: Int
    ) -> MathInsertionVerdict? {
        var cursor = 0
        if let block = units.leadingFrontmatter(), block.isClosed {
            if start <= units.utf16Offset(ofUnit: block.closingEnd) { return .refused }
            cursor = block.end
        }
        let selectionEnd = units.unitLimit(
            beforeUTF16Offset: Edit.line(containing: end, in: storage).fullEndLocation
        )
        let selectionStart = units.unitLimit(beforeUTF16Offset: start)
        var open: OpenRegion?
        while let marker = nextMarker(in: units, from: cursor, before: open == nil ? selectionEnd : units.count) {
            let line = BlockLine(at: marker, in: units), lineEnd = line.range.upperBound
            cursor = units.fullLineEnd(terminatorAt: lineEnd)
            guard line.isBlockMarker(in: units, text: text) else { continue }
            guard let region = open else {
                if line.symbol == 0x60,
                   units.firstIndex(of: 0x60, from: line.run.upperBound, before: lineEnd) != lineEnd { continue }
                open = OpenRegion(
                    marker: line.symbol, length: line.run.count, isFormula: line.isFormula(in: units, text: text),
                    start: line.range.lowerBound, innerStart: cursor
                )
                continue
            }
            guard line.symbol == region.marker, line.run.count >= region.length,
                  line.symbol == 0x24 || line.remainder.allSatisfy({ units[$0].isSpaceOrTab }) else { continue }
            if selectionStart <= lineEnd {
                guard region.isFormula, start >= units.utf16Offset(ofUnit: region.start),
                      end <= units.utf16Offset(ofUnit: lineEnd) else { return .refused }
                return .existingFormula(inner: innerRange(of: region, before: line.range.lowerBound, in: units))
            }
            open = nil
        }
        // An unclosed fence or `$$` block runs to the end of the document.
        return open == nil ? nil : .refused
    }

    private static func innerRange(of region: OpenRegion, before closingLine: Int,
                                   in units: MarkdownFenceScanUnits) -> NSRange
    {
        var end = closingLine
        if end > region.innerStart {
            end -= 1
            if units[end] == 10, end > region.innerStart, units[end - 1] == 13 { end -= 1 }
        }
        let first = units.utf16Offset(ofUnit: region.innerStart)
        return NSRange(first, units.utf16Offset(ofUnit: end) - first)
    }

    private static func nextMarker(in units: MarkdownFenceScanUnits, from start: Int, before end: Int) -> Int? {
        var cursor = start
        while cursor < end {
            let chunkEnd = cursor + min(1024, end - cursor)
            var marker = chunkEnd
            for symbol: UInt8 in [0x24, 0x60, 0x7E] {
                marker = units.firstIndex(of: symbol, from: cursor, before: marker)
            }
            if marker < chunkEnd, marker + 1 < end, units[marker + 1] == units[marker] { return marker }
            cursor = marker == chunkEnd ? chunkEnd : marker + 1
        }
        return nil
    }

    private static func inlineVerdict(in line: MarkdownLine, selection: NSRange) -> MathInsertionVerdict? {
        let units = Array(line.text.utf16), base = line.range.location
        var idx = 0
        while idx < units.count {
            let unit = units[idx]
            if unit == 0x5C {
                idx += 2
                continue
            }
            guard unit == 0x60 || unit == 0x24 else {
                idx += 1
                continue
            }
            let run = units.runEnd(from: idx) - idx
            guard let close = closingRun(in: units, from: idx + run, length: run, of: unit), close > idx + run else {
                idx += run
                continue
            }
            let outer = NSRange(base + idx, close + run - idx)
            let hits = selection.length > 0
                ? selection.location < NSMaxRange(outer) && NSMaxRange(selection) > outer.location
                : selection.location > outer.location && selection.location < NSMaxRange(outer)
            if hits {
                let inside = selection.location >= outer.location && NSMaxRange(selection) <= NSMaxRange(outer)
                return unit == 0x24 && inside
                    ? .existingFormula(inner: NSRange(base + idx + run, close - idx - run))
                    : .refused
            }
            idx = close + run
        }
        return nil
    }

    private static func closingRun(in units: [unichar], from start: Int, length: Int, of marker: unichar) -> Int? {
        var idx = start
        while idx < units.count {
            if marker == 0x24, units[idx] == 0x5C {
                idx += 2
            } else if units[idx] == marker {
                let run = units.runEnd(from: idx) - idx
                if run == length { return idx }
                idx += run
            } else { idx += 1 }
        }
        return nil
    }

    private static func allowsDisplayMath(on lines: [MarkdownLine]) -> Bool {
        var sawContent = false, sawGap = false
        for line in lines {
            if Edit.isBlank(line.text) {
                if sawContent { sawGap = true }
                continue
            }
            if sawGap || startsBlockConstruct(line.text) { return false }
            sawContent = true
        }
        return true
    }

    private static func startsBlockConstruct(_ line: String) -> Bool {
        let units = Array(line.utf16), indent = units.prefix { $0 == 32 }.count
        guard indent <= 3, indent < units.count else { return false }
        let first = units[indent]
        if [0x3E, 0x23, 0x7C].contains(first) { return true }
        if [0x2D, 0x2A, 0x2B].contains(first) { return indent + 1 < units.count && units[indent + 1].isSpaceOrTab }
        let after: Int = units[indent...].firstIndex { !$0.isASCIIDigit } ?? units.count
        return (1 ... 9).contains(after - indent) && after + 1 < units.count
            && (units[after] == 0x2E || units[after] == 0x29) && units[after + 1].isSpaceOrTab
    }
}
