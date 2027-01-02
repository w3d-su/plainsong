internal import SourceTextBuffers
import Foundation

/// The code units of one source string: UTF-8 bytes of a native string, or UTF-16 units of a bridged
/// one. Only ASCII values are compared, so the line rules read either the same.
struct MarkdownFenceScanUnits {
    struct Frontmatter {
        let marker: UInt16, openingEnd: Int, contentStart: Int, closingLineStart: Int, closingEnd: Int, end: Int
        let lineCount: Int
        var isClosed: Bool {
            closingLineStart < closingEnd
        }
    }

    private let utf8: UnsafePointer<UInt8>?, utf16: UnsafePointer<UInt16>?, source: String?, isPureASCII: Bool
    let count: Int

    init(utf8 bytes: UnsafeBufferPointer<UInt8>, source: String) {
        utf8 = bytes.baseAddress
        utf16 = nil
        self.source = source
        count = bytes.count
        isPureASCII = plainsong_is_ascii(bytes.baseAddress, bytes.count)
    }

    init(utf16 units: UnsafePointer<UInt16>, count: Int) {
        utf8 = nil
        utf16 = units
        source = nil
        self.count = count
        isPureASCII = false
    }

    /// Units of a leading U+FEFF, or 0. Tree-sitter and micromark skip it.
    var byteOrderMarkLength: Int {
        utf8.map { count >= 3 && $0[0] == 0xEF && $0[1] == 0xBB && $0[2] == 0xBF ? 3 : 0 }
            ?? (count >= 1 && utf16![0] == 0xFEFF ? 1 : 0)
    }

    subscript(idx: Int) -> UInt16 {
        utf8.map { UInt16($0[idx]) } ?? utf16![idx]
    }

    /// Index of the first matching ASCII unit in `start ..< end`, or `end`.
    func firstIndex(of value: UInt8, from start: Int, before end: Int) -> Int {
        guard start < end else { return end }
        if let utf8 {
            return memchr(utf8 + start, Int32(value), end - start)
                .map { UnsafeRawPointer(utf8).distance(to: $0) } ?? end
        }
        let bytes = UnsafeRawPointer(utf16!), byteCount = end * 2
        var byteOffset = start * 2
        while byteOffset < byteCount {
            guard let found = memchr(bytes + byteOffset, Int32(value), byteCount - byteOffset) else { return end }
            let unitIdx = bytes.distance(to: found) / 2
            if utf16![unitIdx] == UInt16(value) { return unitIdx }
            byteOffset = (unitIdx + 1) * 2
        }
        return end
    }

    func stringIndex(at unit: Int, in text: String) -> String.Index {
        source != nil ? text.utf8.index(text.startIndex, offsetBy: unit) : text.utf16.index(
            text.startIndex,
            offsetBy: unit
        )
    }

    /// The unit bound such that lines starting before it are exactly the lines starting
    /// before UTF-16 `offset`. The line containing `offset - 1` is the last such line,
    /// so rounding a surrogate-pair offset down to its scalar cannot cross a line.
    func unitLimit(beforeUTF16Offset offset: Int) -> Int {
        guard offset > 0 else { return 0 }
        guard let source, !isPureASCII else { return min(offset, count) }
        guard offset <= source.utf16.count else { return count }
        return source.utf8.distance(
            from: source.utf8.startIndex,
            to: source.utf16.index(source.utf16.startIndex, offsetBy: offset - 1)
        ) + 1
    }

    /// UTF-16 offset of the scalar-aligned unit `unit`.
    func utf16Offset(ofUnit unit: Int) -> Int {
        guard let source, !isPureASCII else { return unit }
        return source.utf16.distance(
            from: source.utf16.startIndex,
            to: source.utf8.index(source.utf8.startIndex, offsetBy: unit)
        )
    }

    func fullLineEnd(terminatorAt term: Int) -> Int {
        term < count ? term + ((term + 1 < count && self[term] == 0x0D && self[term + 1] == 0x0A) ? 2 : 1) : count
    }

    func nextTerminator(from start: Int, nextLF: inout Int, nextCR: inout Int) -> Int {
        if nextLF < start { nextLF = firstIndex(of: 0x0A, from: start, before: count) }
        if nextCR < start { nextCR = firstIndex(of: 0x0D, from: start, before: count) }
        return min(nextLF, nextCR)
    }

    /// Start of the line that ends right before the line start `line`, which is not 0.
    func lineStart(above line: Int) -> Int {
        var idx = line - 1
        if self[idx] == 0x0A, idx > 0, self[idx - 1] == 0x0D { idx -= 1 }
        while idx > 0, self[idx - 1] != 0x0A, self[idx - 1] != 0x0D {
            idx -= 1
        }
        return idx
    }

    /// Where the blanks at `start` end, and the column there; a tab reaches the next multiple of 4.
    func indentation(at start: Int, column: Int = 0) -> (end: Int, columns: Int) {
        var idx = start, column = column
        while idx < count, self[idx] == 0x20 || self[idx] == 0x09 {
            column = self[idx] == 0x09 ? column + 4 - column % 4 : column + 1
            idx += 1
        }
        return (idx, column)
    }

    /// Whether the line whose text starts at `start` is an ATX heading or a thematic break.
    func isHeadingOrRule(at start: Int) -> Bool {
        let marker = self[start]
        guard [0x23, 0x2A, 0x2D, 0x5F].contains(marker) else { return false }
        var idx = start, length = 0
        while idx < count, self[idx] == marker || marker != 0x23 && (self[idx] == 0x20 || self[idx] == 0x09) {
            length += self[idx] == marker ? 1 : 0
            idx += 1
        }
        let isAtEnd = idx == count || self[idx] == 0x0A || self[idx] == 0x0D
        if marker != 0x23 { return length >= 3 && isAtEnd }
        return length <= 6 && (isAtEnd || self[idx] == 0x20 || self[idx] == 0x09)
    }

    /// The column where a list item's text starts, or `nil` when no list marker stands at `start`.
    func listItemText(at start: Int, indent: Int) -> Int? {
        var idx = start
        while idx < count, idx - start < 9, 0x30 ... 0x39 ~= self[idx] {
            idx += 1
        }
        guard idx < count, (idx > start ? [0x2E, 0x29] : [0x2A, 0x2B, 0x2D]).contains(self[idx]) else { return nil }
        idx += 1
        let marker = indent + idx - start
        guard idx < count, self[idx] != 0x0A, self[idx] != 0x0D else { return marker + 1 }
        let text = indentation(at: idx, column: marker).columns
        return text == marker ? nil : text > marker + 4 ? marker + 1 : text
    }

    func leadingFrontmatter() -> Frontmatter? {
        let bomLen = byteOrderMarkLength
        guard bomLen < count else { return nil }
        let marker = self[bomLen]
        guard marker == 0x2D || marker == 0x2B,
              let openingEnd = delimiterEnd(at: bomLen, marker: marker) else { return nil }
        let contentStart = fullLineEnd(terminatorAt: openingEnd)
        var lineStart = contentStart, nextLF = -1, nextCR = -1, lineCount = 1
        while lineStart < count {
            lineCount += 1
            if let closingEnd = delimiterEnd(at: lineStart, marker: marker) {
                return .init(
                    marker: marker, openingEnd: openingEnd, contentStart: contentStart,
                    closingLineStart: lineStart, closingEnd: closingEnd, end: fullLineEnd(terminatorAt: closingEnd),
                    lineCount: lineCount
                )
            }
            lineStart = fullLineEnd(terminatorAt: nextTerminator(from: lineStart, nextLF: &nextLF, nextCR: &nextCR))
        }
        return .init(
            marker: marker,
            openingEnd: openingEnd,
            contentStart: contentStart,
            closingLineStart: count,
            closingEnd: count,
            end: count,
            lineCount: lineCount
        )
    }

    private func delimiterEnd(at start: Int, marker: UInt16) -> Int? {
        guard count - start >= 3, self[start] == marker, self[start + 1] == marker,
              self[start + 2] == marker else { return nil }
        var idx = start + 3
        while idx < count, self[idx] == 0x20 || self[idx] == 0x09 {
            idx += 1
        }
        return idx == count || self[idx] == 0x0A || self[idx] == 0x0D ? idx : nil
    }
}

/// Consumes source lines one at a time and tracks the open fence.
struct MarkdownFenceLineScan {
    /// `indent` counts columns before the marker run, a tab reaching the next multiple of 4.
    struct OpenFence { let marker: UInt16, length: Int, lineStart: Int, indent: Int }
    private struct FenceLine { let fence: OpenFence, restIsBlank: Bool, canOpen: Bool }

    let units: MarkdownFenceScanUnits
    /// The leading frontmatter block, or `nil` when the first line opens no closed block.
    let frontmatter: MarkdownFenceScanUnits.Frontmatter?
    /// Closers must sit less than four columns deeper than their opener, so under `.anyWhitespace`
    /// indented code cannot close a root fence. Completion and the forward scan of
    /// `openingFenceNeedsClosing` set it.
    var closersStayWithinOpenerIndent = false
    /// Under `.anyWhitespace`, an opening fence four or more columns deep counts only inside a list item.
    var skipsIndentedCode = false
    /// `.commonMark` indentation: at most three spaces and no tab.
    private let isCommonMark: Bool
    /// Unit index of the next line to consume.
    private(set) var position: Int, openFence: OpenFence?
    private var nextLF = -1, nextCR = -1

    /// Unit index just past the leading frontmatter block, or 0 when there is none.
    var frontmatterEnd: Int {
        frontmatter?.end ?? 0
    }

    init(units: MarkdownFenceScanUnits, indentation: MarkdownFenceScanner.Indentation) {
        self.units = units
        isCommonMark = indentation == .commonMark
        frontmatter = units.leadingFrontmatter().flatMap { $0.isClosed ? $0 : nil }
        position = frontmatter?.end ?? 0
    }

    /// Consumes the line at `position`. Returns `true` when it closed the open fence.
    @discardableResult
    mutating func consumeLine() -> Bool {
        guard let line = readFenceLine() else { return false }
        guard let open = openFence else {
            if line.canOpen, !skipsIndentedCode || !isIndentedCode(line.fence) { openFence = line.fence }
            return false
        }
        guard line.restIsBlank, canClose(open, with: line.fence) else { return false }
        openFence = nil
        return true
    }

    /// Consumes every remaining line and reports whether they leave fenced code unbalanced: a fence
    /// still open at the end, or one whose content holds a line that can only open another block. A
    /// fence typed above existing blocks leaves one or the other; blocks already there read as balanced.
    mutating func consumeRemainingLinesLeavesFenceUnbalanced() -> Bool {
        while position < units.count {
            guard let line = readFenceLine() else { continue }
            if let open = openFence {
                guard canClose(open, with: line.fence) else { continue }
                if line.restIsBlank { openFence = nil } else if line.canOpen { return true }
            } else if line.canOpen { openFence = line.fence }
        }
        return openFence != nil
    }

    /// Four or more columns deeper than its opener, a fence-like line is the block's content
    /// (CommonMark allows a closing fence three columns of indentation in its container).
    private func canClose(_ open: OpenFence, with line: OpenFence) -> Bool {
        line.marker == open.marker && line.length >= open.length
            && (!closersStayWithinOpenerIndent || line.indent < open.indent + 4)
    }

    /// Whether the fence line belongs to an indented code block: it sits four or more columns deeper
    /// than the text of the list item around it, or than the margin when there is none.
    private func isIndentedCode(_ fence: OpenFence) -> Bool {
        guard fence.indent >= 4 else { return false }
        // An item's text can start no deeper than `limit`. The first line of each paragraph above lowers it.
        var limit = fence.indent, paragraph: Int?, line = fence.lineStart
        let floor = max(frontmatterEnd, line - 4096)
        while line > floor, limit > 0 {
            line = units.lineStart(above: line)
            let (idx, indent) = units.indentation(at: line == 0 ? units.byteOrderMarkLength : line)
            guard idx < units.count, units[idx] != 0x0A, units[idx] != 0x0D else {
                limit = min(limit, paragraph ?? limit)
                paragraph = nil
                continue
            }
            if !units.isHeadingOrRule(at: idx) {
                guard let text = units.listItemText(at: idx, indent: indent) else {
                    paragraph = indent
                    continue
                }
                if indent < limit, text <= limit { return fence.indent >= text + 4 }
            }
            limit = min(limit, indent)
            paragraph = nil
        }
        // The search gives up far from the fence and then takes it for one.
        return limit == 0 || line <= frontmatterEnd
    }

    /// Moves `position` past the current line and returns its marker run when the line
    /// is a fence line.
    private mutating func readFenceLine() -> FenceLine? {
        let lineStart = position, count = units.count
        let indentStart = lineStart == 0 ? units.byteOrderMarkLength : lineStart
        guard let runStart = fenceRunStart(at: indentStart) else { return skipLine(from: lineStart) }
        let marker = units[runStart]
        var idx = runStart
        while idx < count, units[idx] == marker {
            idx += 1
        }
        let length = idx - runStart
        guard length >= 3 else { return skipLine(from: idx) }
        var restBlank = true, restTick = false
        while idx < count, units[idx] != 0x0A, units[idx] != 0x0D {
            if units[idx] == 0x60 {
                restTick = true
                restBlank = false
            } else if units[idx] != 0x20, units[idx] != 0x09 { restBlank = false }
            idx += 1
        }
        position = units.fullLineEnd(terminatorAt: idx)
        let indent = units.indentation(at: indentStart).columns
        return FenceLine(
            fence: OpenFence(marker: marker, length: length, lineStart: lineStart, indent: indent),
            restIsBlank: restBlank, canOpen: marker == 0x7E || !restTick
        )
    }

    private mutating func skipLine(from start: Int) -> FenceLine? {
        position = units.fullLineEnd(terminatorAt: units.nextTerminator(from: start, nextLF: &nextLF, nextCR: &nextCR))
        return nil
    }

    /// Index of the first `` ` `` or `~` after the line's indentation, or `nil` when the
    /// line starts with anything else or the indentation rule rejects it.
    private func fenceRunStart(at lineStart: Int) -> Int? {
        var idx = lineStart, spaces = 0
        while idx < units.count {
            let unit = units[idx]
            if unit == 0x60 || unit == 0x7E { return !isCommonMark || spaces <= 3 ? idx : nil }
            if unit == 0x20 { spaces += 1 } else if unit != 0x09 || isCommonMark { return nil }
            idx += 1
        }
        return nil
    }
}
