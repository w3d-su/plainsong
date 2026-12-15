import Foundation

/// The code units of one source string: contiguous UTF-8 bytes of a native string, or
/// UTF-16 units of a bridged one. Only ASCII values are compared, and every non-ASCII
/// code unit is at least 0x80 in both encodings, so the line rules read either the same.
///
/// The loops walk raw pointers and search with `memchr` because the hosted test gates
/// run unoptimized builds, where `Range` and generic iteration are far slower.
struct MarkdownFenceScanUnits {
    private let utf8: UnsafePointer<UInt8>?
    private let utf16: UnsafePointer<UInt16>?
    /// Native source for UTF-8 ↔ UTF-16 offset conversion; `nil` for UTF-16 units.
    private let source: String?
    let count: Int

    init(utf8 bytes: UnsafeBufferPointer<UInt8>, source: String) {
        utf8 = bytes.baseAddress
        utf16 = nil
        self.source = source
        count = bytes.count
    }

    init(utf16 units: UnsafePointer<UInt16>, count: Int) {
        utf8 = nil
        utf16 = units
        source = nil
        self.count = count
    }

    subscript(index: Int) -> UInt16 {
        if let utf8 {
            return UInt16(utf8[index])
        }
        return utf16![index]
    }

    /// Units of a leading U+FEFF, or 0. Tree-sitter and micromark skip it, so a
    /// frontmatter opener directly after it still starts the document.
    var byteOrderMarkLength: Int {
        if let utf8 {
            return count >= 3 && utf8[0] == 0xEF && utf8[1] == 0xBB && utf8[2] == 0xBF ? 3 : 0
        }
        return count >= 1 && utf16![0] == 0xFEFF ? 1 : 0
    }

    /// Index of the first matching ASCII unit in `start ..< end`, or `end`.
    func firstIndex(of value: UInt8, from start: Int, before end: Int) -> Int {
        guard start < end else { return end }

        if let utf8 {
            guard let found = memchr(utf8 + start, Int32(value), end - start) else {
                return end
            }
            return UnsafeRawPointer(utf8).distance(to: UnsafeRawPointer(found))
        }

        // Search the UTF-16 bytes for the low byte, then confirm the whole unit: a match
        // can be either byte of an unrelated unit such as U+4E0A.
        let bytes = UnsafeRawPointer(utf16!)
        let byteCount = end * 2
        var byteOffset = start * 2
        while byteOffset < byteCount {
            guard let found = memchr(bytes + byteOffset, Int32(value), byteCount - byteOffset) else {
                return end
            }
            let unitIndex = bytes.distance(to: UnsafeRawPointer(found)) / 2
            if utf16![unitIndex] == UInt16(value) {
                return unitIndex
            }
            byteOffset = (unitIndex + 1) * 2
        }
        return end
    }

    func stringIndex(at unit: Int, in text: String) -> String.Index {
        if source != nil { return text.utf8.index(text.startIndex, offsetBy: unit) }
        return text.utf16.index(text.startIndex, offsetBy: unit)
    }

    /// The unit bound such that lines starting before it are exactly the lines starting
    /// before UTF-16 `offset`. The line containing `offset - 1` is the last such line,
    /// so rounding a surrogate-pair offset down to its scalar cannot cross a line.
    func unitLimit(beforeUTF16Offset offset: Int) -> Int {
        guard offset > 0 else {
            return 0
        }
        guard let source else {
            return min(offset, count)
        }

        let utf16 = source.utf16
        guard offset <= utf16.count else {
            return count
        }
        let index = utf16.index(utf16.startIndex, offsetBy: offset - 1)
        return source.utf8.distance(from: source.utf8.startIndex, to: index) + 1
    }

    /// UTF-16 offset of the scalar-aligned unit `unit`.
    func utf16Offset(ofUnit unit: Int) -> Int {
        guard let source else {
            return unit
        }

        let index = source.utf8.index(source.utf8.startIndex, offsetBy: unit)
        return source.utf16.distance(from: source.utf16.startIndex, to: index)
    }

    func publicFence(_ fence: MarkdownFenceLineScan.OpenFence) -> MarkdownFence {
        MarkdownFence(
            marker: fence.marker == 0x60 ? .backtick : .tilde,
            length: fence.length,
            openingLineStart: utf16Offset(ofUnit: fence.lineStart)
        )
    }
}

/// Consumes source lines one at a time and tracks the open fence.
///
/// ASCII values are literals: `0x0A` LF, `0x0D` CR, `0x20` space, `0x09` tab, `0x60`
/// backtick, `0x7E` tilde, `0x2D` `-`, `0x2B` `+`. Static constants would cost a lazy
/// global accessor call per comparison in unoptimized builds.
struct MarkdownFenceLineScan {
    struct OpenFence {
        let marker: UInt16
        let length: Int
        /// Unit index of the opening line's first unit.
        let lineStart: Int
        /// Columns of indentation before the marker run, a tab reaching the next multiple of 4.
        let indent: Int
    }

    /// The closing delimiter has an empty range at EOF when the opener is unmatched.
    struct Frontmatter {
        /// `-` or `+`.
        let marker: UInt16
        let openingEnd: Int
        /// First unit of the line after the opening fence line.
        let contentStart: Int
        /// First unit of the closing fence line.
        let closingLineStart: Int
        let closingEnd: Int
        let lineCount: Int
        /// Just past the closing fence line's terminator, or the end of the source.
        let end: Int

        var isClosed: Bool {
            closingLineStart < closingEnd
        }
    }

    let units: MarkdownFenceScanUnits
    /// `.commonMark` indentation: at most three spaces and no tab.
    private let isCommonMark: Bool
    /// Unit index of the next line to consume.
    private(set) var position = 0
    private(set) var openFence: OpenFence?
    /// Closers must sit less than four columns deeper than their opener, so under
    /// `.anyWhitespace` indented code cannot close a root fence. Only the forward scan of
    /// `openingFenceNeedsClosing` sets this, after the opening line.
    var closersStayWithinOpenerIndent = false
    /// The leading frontmatter block, or `nil` when the first line opens no closed block.
    let frontmatter: Frontmatter?
    /// Unit index just past the leading frontmatter block, or 0 when there is none.
    var frontmatterEnd: Int {
        frontmatter?.end ?? 0
    }

    /// Each search advances independently, including when one terminator is absent.
    private var nextLineFeed = -1
    private var nextCarriageReturn = -1

    init(units: MarkdownFenceScanUnits, indentation: MarkdownFenceScanner.Indentation) {
        self.units = units
        isCommonMark = indentation == .commonMark
        let block = units.leadingFrontmatter()
        frontmatter = block?.isClosed == true ? block : nil
        position = frontmatterEnd
    }

    /// Consumes the line at `position`. Returns `true` when it closed the open fence.
    @discardableResult
    mutating func consumeLine() -> Bool {
        let lineStart = position
        guard let line = readFenceLine() else {
            return false
        }

        if let open = openFence {
            guard line.marker == open.marker, line.length >= open.length, line.restIsBlank,
                  canClose(open, with: line)
            else {
                return false
            }
            openFence = nil
            return true
        }

        if line.marker == 0x7E || !line.restHasBacktick {
            openFence = OpenFence(marker: line.marker, length: line.length, lineStart: lineStart, indent: line.indent)
        }
        return false
    }

    /// Consumes every remaining line and reports whether they leave fenced code
    /// unbalanced: a fence still open at the end of the source, or a fence whose content
    /// holds a line that can only be another block's opening fence (a run of the fence's
    /// own marker, at least as long, followed by an info string).
    ///
    /// An opening fence typed above existing code blocks leaves one or the other: its
    /// block runs to the end, closes on a later block's bare opening fence and leaves that
    /// block's closing fence open, or takes a later block's labelled opening fence as
    /// content. The lines of a block that was already there read as balanced.
    mutating func consumeRemainingLinesLeavesFenceUnbalanced() -> Bool {
        while position < units.count {
            let lineStart = position
            guard let line = readFenceLine() else {
                continue
            }

            if let open = openFence {
                guard line.marker == open.marker, line.length >= open.length, canClose(open, with: line) else {
                    continue
                }
                if line.restIsBlank {
                    openFence = nil
                } else if line.marker == 0x7E || !line.restHasBacktick {
                    return true
                }
                continue
            }

            if line.marker == 0x7E || !line.restHasBacktick {
                openFence = .init(marker: line.marker, length: line.length, lineStart: lineStart, indent: line.indent)
            }
        }
        return openFence != nil
    }

    /// Four or more columns deeper than its opener, a fence-like line is the block's content
    /// (CommonMark allows a closing fence three columns of indentation in its container).
    private func canClose(_ open: OpenFence, with line: FenceLine) -> Bool {
        !closersStayWithinOpenerIndent || line.indent < open.indent + 4
    }

    private struct FenceLine {
        let marker: UInt16
        let length: Int
        /// Columns of indentation before the marker run, a tab reaching the next multiple of 4.
        let indent: Int
        /// Only spaces and tabs follow the marker run.
        let restIsBlank: Bool
        let restHasBacktick: Bool
    }

    /// Moves `position` past the current line and returns its marker run when the line
    /// is a fence line.
    private mutating func readFenceLine() -> FenceLine? {
        let count = units.count
        let indentationStart = position == 0 ? units.byteOrderMarkLength : position
        guard let runStart = fenceRunStart(at: indentationStart) else {
            position = units.fullLineEnd(terminatorAt: nextTerminator(from: position))
            return nil
        }

        let marker = units[runStart]
        let indent = indentColumns(from: indentationStart, to: runStart)
        var index = runStart
        while index < count, units[index] == marker {
            index += 1
        }
        let length = index - runStart
        guard length >= 3 else {
            position = units.fullLineEnd(terminatorAt: nextTerminator(from: index))
            return nil
        }

        var restIsBlank = true
        var restHasBacktick = false
        while index < count {
            let rest = units[index]
            if rest == 0x0A || rest == 0x0D {
                break
            }
            if rest == 0x60 {
                restHasBacktick = true
                restIsBlank = false
            } else if rest != 0x20, rest != 0x09 {
                restIsBlank = false
            }
            index += 1
        }
        position = units.fullLineEnd(terminatorAt: index)
        return FenceLine(
            marker: marker,
            length: length,
            indent: indent,
            restIsBlank: restIsBlank,
            restHasBacktick: restHasBacktick
        )
    }

    /// Columns of the spaces and tabs in `start ..< end`, a tab reaching the next multiple of 4.
    private func indentColumns(from start: Int, to end: Int) -> Int {
        var columns = 0
        var index = start
        while index < end {
            columns = units[index] == 0x09 ? columns + 4 - columns % 4 : columns + 1
            index += 1
        }
        return columns
    }

    /// Index of the first `` ` `` or `~` after the line's indentation, or `nil` when the
    /// line starts with anything else or the indentation rule rejects it.
    private func fenceRunStart(at lineStart: Int) -> Int? {
        let count = units.count
        var index = lineStart
        var spaces = 0
        while index < count {
            let unit = units[index]
            if unit == 0x60 || unit == 0x7E {
                return !isCommonMark || spaces <= 3 ? index : nil
            }
            if unit == 0x20 {
                spaces += 1
            } else if unit != 0x09 || isCommonMark {
                return nil
            }
            index += 1
        }
        return nil
    }

    private mutating func nextTerminator(from start: Int) -> Int {
        if nextLineFeed < start {
            nextLineFeed = units.firstIndex(of: 0x0A, from: start, before: units.count)
        }
        if nextCarriageReturn < start {
            nextCarriageReturn = units.firstIndex(of: 0x0D, from: start, before: units.count)
        }
        return min(nextLineFeed, nextCarriageReturn)
    }
}

extension MarkdownFenceScanUnits {
    func fullLineEnd(terminatorAt terminator: Int) -> Int {
        guard terminator < count else {
            return count
        }
        if terminator + 1 < count, self[terminator] == 0x0D, self[terminator + 1] == 0x0A {
            return terminator + 2
        }
        return terminator + 1
    }

    func leadingFrontmatter() -> MarkdownFenceLineScan.Frontmatter? {
        let start = byteOrderMarkLength
        guard start < count else { return nil }
        let marker = self[start]
        guard marker == 0x2D || marker == 0x2B, let openingEnd = delimiterEnd(at: start, marker: marker) else {
            return nil
        }
        let contentStart = fullLineEnd(terminatorAt: openingEnd)
        var lineStart = contentStart
        var lineCount = 1
        while lineStart < count {
            lineCount += 1
            if let closingEnd = delimiterEnd(at: lineStart, marker: marker) {
                return .init(marker: marker, openingEnd: openingEnd, contentStart: contentStart,
                             closingLineStart: lineStart, closingEnd: closingEnd, lineCount: lineCount,
                             end: fullLineEnd(terminatorAt: closingEnd))
            }
            var cursor = lineStart
            repeat {
                let end = cursor + min(count - cursor, 256)
                let lf = firstIndex(of: 0x0A, from: cursor, before: end)
                cursor = firstIndex(of: 0x0D, from: cursor, before: lf)
                if cursor < end { break }
            } while cursor < count
            lineStart = fullLineEnd(terminatorAt: cursor)
        }
        return .init(marker: marker, openingEnd: openingEnd, contentStart: contentStart,
                     closingLineStart: count, closingEnd: count, lineCount: lineCount, end: count)
    }

    private func delimiterEnd(at start: Int, marker: UInt16) -> Int? {
        guard count - start >= 3, self[start] == marker, self[start + 1] == marker, self[start + 2] == marker
        else {
            return nil
        }
        var index = start + 3
        while index < count, self[index] == 0x20 || self[index] == 0x09 {
            index += 1
        }
        return index == count || self[index] == 0x0A || self[index] == 0x0D ? index : nil
    }
}
