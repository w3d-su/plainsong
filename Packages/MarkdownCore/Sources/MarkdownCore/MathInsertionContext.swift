import Foundation

/// Outcome of the conservative context guard for the math insertion commands.
enum MathInsertionVerdict: Equatable {
    /// Insertion may proceed.
    case allowed
    /// The context cannot safely take a new formula; the command is a no-op.
    case refused
    /// The selection is already inside a formula; the command selects `inner`.
    case existingFormula(inner: NSRange)
}

/// Conservative, line-level guard for Format ▸ Insert Inline Math / Insert Display Math.
///
/// It runs only when a command is invoked (never per keystroke or selection change)
/// and looks at UTF-16 lines, not a parse tree. Rules:
/// 1. Refuse when the selection touches the leading YAML (`---`) or TOML (`+++`)
///    frontmatter block that `MarkdownFenceScanner.frontmatter(in:)` reads; an unclosed
///    opener is not frontmatter.
/// 2. Refuse inside fenced code (``` or ~~~, closing fence of the same character and at
///    least the opener's length, up to three spaces of indent). A `math` fence and a
///    `$$` block are formulas instead: a selection inside them selects the inner lines.
/// 3. Refuse inside (or partially overlapping) an inline code span on the selected lines.
/// 4. A `$…$` / `$$…$$` span paired on one line (ignoring `\$`) is an existing formula.
/// 5. MDX only: refuse on selected lines that start with `import ` or `export `.
/// 6. Display math also refuses a selected line that starts (after ≤3 spaces) with `>`,
///    `#`, `|` or a list marker, and a selection that spans more than one paragraph.
///
/// Known limitations, accepted: MDX `{…}` expressions and JSX are not detected;
/// blockquote/list/table containers, indented code, HTML blocks, and setext headings
/// are only approximated by the line-prefix checks in rule 6; formulas spanning
/// several lines other than `$$` blocks and math fences are not recognised. The
/// edit is one Undo away and the preview reports formula errors.
enum MathInsertionContext {
    static func evaluate(
        in text: String,
        selection: NSRange,
        fileKind: FileKind,
        display: Bool
    ) -> MathInsertionVerdict {
        let selection = MarkdownTextEditingSupport.clamped(selection, to: text)
        let start = selection.location
        let end = NSMaxRange(selection)

        if let verdict = blockVerdict(in: text, start: start, end: end) { return verdict }

        let lines = MarkdownTextEditingSupport.lines(overlapping: selection, in: text)
        if fileKind == .mdx, lines.contains(where: isMDXModuleLine) { return .refused }
        for line in lines {
            if let verdict = inlineVerdict(in: line, selection: selection) { return verdict }
        }
        if display, !allowsDisplayMath(on: lines) { return .refused }
        return .allowed
    }

    // MARK: - Lines

    private static func isMDXModuleLine(_ line: MarkdownLine) -> Bool {
        line.text.hasPrefix("import ") || line.text.hasPrefix("export ")
    }

    // MARK: - Frontmatter, fences, and `$$` blocks

    private struct OpenRegion {
        let marker: unichar
        let length: Int
        let isFormula: Bool
        let start: Int
        let innerStart: Int

        func innerRange(before closingLine: Int, in units: MarkdownFenceScanUnits) -> NSRange {
            var end = closingLine
            if end > innerStart {
                end -= 1
                if units[end] == 10, end > innerStart, units[end - 1] == 13 { end -= 1 }
            }
            let first = units.utf16Offset(ofUnit: innerStart)
            return NSRange(location: first, length: units.utf16Offset(ofUnit: end) - first)
        }
    }

    private struct BlockLine {
        let range: Range<Int>
        let run: Range<Int>
        let symbol: unichar

        init(at marker: Int, in units: MarkdownFenceScanUnits) {
            var start = marker
            while start > 0, units[start - 1] != 10, units[start - 1] != 13 {
                start -= 1
            }
            symbol = units[marker]
            var runEnd = marker + 2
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

        func hasValidPrefix(in units: MarkdownFenceScanUnits, text: String) -> Bool {
            let indent = range.lowerBound ..< run.lowerBound
            if symbol == dollar {
                guard run.count == 2, indent.count < 4 || indent.prefix(4).contains(where: { units[$0] != 32 })
                else { return false }
                var needsUnicodeCheck = false
                for index in range where !run.contains(index) {
                    let unit = units[index]
                    if unit == 32 || unit == 9 { continue }
                    if unit < 0x80 { return false }
                    needsUnicodeCheck = true
                }
                return !needsUnicodeCheck ||
                    string(in: range, units: units, text: text).trimmingCharacters(in: .whitespaces) == "$$"
            }
            return run.count >= 3 && indent.count <= 3 && indent.allSatisfy { units[$0] == 32 }
        }

        var remainder: Range<Int> {
            run.upperBound ..< range.upperBound
        }

        func isFormula(in units: MarkdownFenceScanUnits, text: String) -> Bool {
            if symbol == dollar { return true }
            let info = string(in: remainder, units: units, text: text).trimmingCharacters(in: .whitespaces)
            return info.split(whereSeparator: { $0 == " " || $0 == "\t" }).first?.lowercased() == "math"
        }
    }

    private static func blockVerdict(in text: String, start: Int, end: Int) -> MathInsertionVerdict? {
        MarkdownFenceScanner.withScanUnits(of: text) { units in
            blockVerdict(in: units, text: text, start: start, end: end)
        }
    }

    private static func blockVerdict(
        in units: MarkdownFenceScanUnits, text: String, start: Int, end: Int
    ) -> MathInsertionVerdict? {
        var cursor = 0
        if let block = units.leadingFrontmatter(), block.isClosed {
            if start <= units.utf16Offset(ofUnit: block.closingEnd) { return .refused }
            cursor = block.end
        }
        let lastLine = MarkdownTextEditingSupport.line(containing: end, in: text)
        let selectionEnd = units.unitLimit(beforeUTF16Offset: lastLine.fullEndLocation)
        let selectionStart = units.unitLimit(beforeUTF16Offset: start)
        var openRegion: OpenRegion?
        while let marker = nextBlockMarker(
            in: units,
            from: cursor,
            before: openRegion == nil ? selectionEnd : units.count
        ) {
            let line = BlockLine(at: marker, in: units)
            let lineEnd = line.range.upperBound
            cursor = units.fullLineEnd(terminatorAt: lineEnd)
            guard line.hasValidPrefix(in: units, text: text) else { continue }
            if let region = openRegion {
                guard line.symbol == region.marker, line.run.count >= region.length,
                      line.symbol == dollar || line.remainder.allSatisfy({ units[$0] == 32 || units[$0] == 9 })
                else { continue }
                if selectionStart <= lineEnd {
                    guard region.isFormula, start >= units.utf16Offset(ofUnit: region.start),
                          end <= units.utf16Offset(ofUnit: lineEnd) else { return .refused }
                    return .existingFormula(inner: region.innerRange(before: line.range.lowerBound, in: units))
                }
                openRegion = nil
            } else {
                if line.symbol == backtick,
                   units.firstIndex(of: 0x60, from: line.run.upperBound, before: lineEnd) != lineEnd { continue }
                openRegion = OpenRegion(marker: line.symbol, length: line.run.count,
                                        isFormula: line.isFormula(in: units, text: text),
                                        start: line.range.lowerBound, innerStart: cursor)
            }
        }
        // An unclosed fence or `$$` block runs to the end of the document.
        return openRegion == nil ? nil : .refused
    }

    private static func nextBlockMarker(in units: MarkdownFenceScanUnits, from start: Int, before end: Int) -> Int? {
        var cursor = start
        while cursor < end {
            let chunkEnd = cursor + min(1024, end - cursor)
            let dollar = units.firstIndex(of: 0x24, from: cursor, before: chunkEnd)
            let backtick = units.firstIndex(of: 0x60, from: cursor, before: dollar)
            let marker = units.firstIndex(of: 0x7E, from: cursor, before: backtick)
            if marker < chunkEnd, marker + 1 < end, units[marker + 1] == units[marker] { return marker }
            cursor = marker == chunkEnd ? chunkEnd : marker + 1
        }
        return nil
    }

    private static func string(in range: Range<Int>, units: MarkdownFenceScanUnits, text: String) -> String {
        let start = units.stringIndex(at: range.lowerBound, in: text)
        let end = units.stringIndex(at: range.upperBound, in: text)
        return String(decoding: text.utf16[start ..< end], as: UTF16.self)
    }

    // MARK: - Inline code and `$…$` spans

    private static func inlineVerdict(in line: MarkdownLine, selection: NSRange) -> MathInsertionVerdict? {
        let units = Array(line.text.utf16)
        let base = line.range.location
        var index = 0
        while index < units.count {
            let unit = units[index]
            if unit == backslash {
                index += 2
                continue
            }
            guard unit == backtick || unit == dollar else {
                index += 1
                continue
            }
            let run = runLength(units, at: index, of: unit)
            guard let close = closingRun(in: units, from: index + run, length: run, of: unit),
                  close > index + run
            else {
                index += run
                continue
            }
            let outer = NSRange(location: base + index, length: close + run - index)
            let intersects = selection.length > 0
                ? selection.location < NSMaxRange(outer) && NSMaxRange(selection) > outer.location
                : selection.location > outer.location && selection.location < NSMaxRange(outer)
            if intersects {
                let contained = selection.location >= outer.location && NSMaxRange(selection) <= NSMaxRange(outer)
                guard unit == dollar, contained else { return .refused }
                let inner = NSRange(location: base + index + run, length: close - index - run)
                return .existingFormula(inner: inner)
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

    // MARK: - Display math

    private static func allowsDisplayMath(on lines: [MarkdownLine]) -> Bool {
        var sawContent = false
        var sawGapAfterContent = false
        for line in lines {
            if MarkdownTextEditingSupport.isBlank(line.text) {
                if sawContent { sawGapAfterContent = true }
                continue
            }
            if sawGapAfterContent || startsBlockConstruct(line.text) { return false }
            sawContent = true
        }
        return true
    }

    private static func startsBlockConstruct(_ line: String) -> Bool {
        let units = Array(line.utf16)
        let indent = leadingSpaces(units)
        guard indent <= 3, indent < units.count else { return false }
        let first = units[indent]
        if first == 0x3E || first == 0x23 || first == 0x7C { return true } // > # |
        if first == 0x2D || first == 0x2A || first == 0x2B { // - * +
            let next = indent + 1
            return next < units.count && (units[next] == 32 || units[next] == 9)
        }
        var digits = 0
        while indent + digits < units.count, (0x30 ... 0x39).contains(units[indent + digits]) {
            digits += 1
        }
        let after = indent + digits
        guard digits > 0, digits <= 9, after + 1 < units.count else { return false }
        return (units[after] == 0x2E || units[after] == 0x29) && (units[after + 1] == 32 || units[after + 1] == 9)
    }

    // MARK: - Helpers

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

    private static let backtick: unichar = 0x60
    private static let dollar: unichar = 0x24
    private static let backslash: unichar = 0x5C
}
