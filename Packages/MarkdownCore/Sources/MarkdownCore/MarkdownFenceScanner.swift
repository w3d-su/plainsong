import Foundation

/// The opening line of a fenced code block that is still open.
public struct MarkdownFence: Equatable, Sendable {
    public enum Marker: Equatable, Sendable { case backtick, tilde }
    public let marker: Marker, length: Int, openingLineStart: Int
    public init(marker: Marker, length: Int, openingLineStart: Int) {
        self.marker = marker
        self.length = length
        self.openingLineStart = openingLineStart
    }
}

/// A closed leading frontmatter block, in UTF-16 offsets of the source.
public struct MarkdownFrontmatter: Equatable, Sendable {
    public enum Format: Equatable, Sendable { case yaml, toml }
    public let format: Format, range: NSRange, contentRange: NSRange
    public init(format: Format, range: NSRange, contentRange: NSRange) {
        self.format = format
        self.range = range
        self.contentRange = contentRange
    }
}

/// Single shared CommonMark 0.31 §4.5 fence & frontmatter scanner for highlighting, editing, and completion.
public enum MarkdownFenceScanner {
    public enum Indentation: Sendable { case commonMark, anyWhitespace }

    /// The fence left open by the lines that start before UTF-16 `location`, or `nil`
    /// when those lines end outside fenced code. The line containing `location` counts
    /// when it starts before it.
    public static func openFence(
        in source: String, before location: Int, indentation: Indentation = .commonMark,
        closersStayWithinOpenerIndent: Bool = false
    ) -> MarkdownFence? {
        location > 0 && !source.isEmpty ? withScanUnits(of: source) { openFence(
            in: $0,
            before: location,
            indentation: indentation,
            closersStayWithinOpenerIndent: closersStayWithinOpenerIndent
        ) } : nil
    }

    /// Whether Enter after the opening fence on the line starting at UTF-16 `lineStart` should add a
    /// closing fence. That line must open a fence outside fenced code and the frontmatter. An existing
    /// opener keeps its first matching closer; a freshly typed one preserves balanced blocks below it.
    public static func openingFenceNeedsClosing(
        in source: String, lineStart: Int, indentation: Indentation = .commonMark, afterTypingFence: Bool = false
    ) -> Bool {
        !source.isEmpty && lineStart >= 0 && withScanUnits(of: source) {
            openingFenceNeedsClosing(
                in: $0, lineStart: lineStart, indentation: indentation, afterTypingFence: afterTypingFence
            )
        }
    }

    /// The UTF-16 range of the leading `---`/`+++` frontmatter block through its closing
    /// line's terminator, or `nil` when the first line opens no closed block.
    public static func frontmatterRange(in source: String) -> NSRange? {
        frontmatter(in: source)?.range
    }

    /// The leading `---`/`+++` frontmatter block, or `nil` when the first line opens no
    /// closed block. Frontmatter key completion, line-break conversion and WorkspaceKit's
    /// sibling key scraping read the block through this.
    public static func frontmatter(in source: String) -> MarkdownFrontmatter? {
        source.isEmpty ? nil : withScanUnits(of: source) { frontmatter(in: $0) }
    }

    public static func contextRange(in source: String, expanding range: NSRange,
                                    indentation: Indentation = .commonMark) -> NSRange
    {
        !source.isEmpty && range.location != NSNotFound
            ? withScanUnits(of: source) { contextRange(in: $0, expanding: range, indentation: indentation) } : range
    }

    static func openFence(
        in units: MarkdownFenceScanUnits, before location: Int, indentation: Indentation,
        closersStayWithinOpenerIndent: Bool = false
    ) -> MarkdownFence? {
        var scan = MarkdownFenceLineScan(units: units, indentation: indentation)
        scan.closersStayWithinOpenerIndent = closersStayWithinOpenerIndent
        let limit = units.unitLimit(beforeUTF16Offset: location)
        while scan.position < limit, scan.position < units.count {
            scan.consumeLine()
        }
        return scan.openFence.map {
            MarkdownFence(
                marker: $0.marker == 0x60 ? .backtick : .tilde,
                length: $0.length,
                openingLineStart: units.utf16Offset(ofUnit: $0.lineStart)
            )
        }
    }

    /// Whether the lines that start before UTF-16 `location` leave a fence open, at any depth of a list.
    /// An opening fence that an indented code block shows opens nothing.
    static func isInsideFence(in source: String, before location: Int) -> Bool {
        location > 0 && !source.isEmpty && withScanUnits(of: source) { units in
            var scan = MarkdownFenceLineScan(units: units, indentation: .anyWhitespace)
            scan.closersStayWithinOpenerIndent = true
            scan.skipsIndentedCode = true
            let limit = units.unitLimit(beforeUTF16Offset: location)
            while scan.position < limit, scan.position < units.count {
                scan.consumeLine()
            }
            return scan.openFence != nil
        }
    }

    /// The closed frontmatter and the closed fenced blocks that reach into `range`, in order, each
    /// from its opening line through its closing one.
    public static func closedBlocks(in source: String, within range: NSRange) -> [NSRange] {
        guard !source.isEmpty, range.length > 0 else { return [] }
        return withScanUnits(of: source) { units in
            var scan = MarkdownFenceLineScan(units: units, indentation: .commonMark), blocks: [NSRange] = []
            func add(_ start: Int, _ end: Int) {
                let end = units.utf16Offset(ofUnit: end)
                guard end > range.location else { return }
                let start = units.utf16Offset(ofUnit: start)
                blocks.append(NSRange(start, end - start))
            }
            if scan.frontmatterEnd > 0 { add(0, scan.frontmatterEnd) }
            let floor = units.unitLimit(beforeUTF16Offset: range.location)
            let limit = units.unitLimit(beforeUTF16Offset: NSMaxRange(range))
            while scan.position < limit, scan.position < units.count {
                let open = scan.openFence
                if scan.consumeLine(), let open, scan.position > floor { add(open.lineStart, scan.position) }
            }
            return blocks
        }
    }

    static func canStartFence(in source: String, lineStart: Int, indentation: Indentation) -> Bool {
        lineStart >= 0 && !source.isEmpty && withScanUnits(of: source) {
            scanToOpeningLine(in: $0, lineStart: lineStart, indentation: indentation) != nil
        }
    }

    private static func scanToOpeningLine(
        in units: MarkdownFenceScanUnits, lineStart: Int, indentation: Indentation
    ) -> MarkdownFenceLineScan? {
        var scan = MarkdownFenceLineScan(units: units, indentation: indentation)
        // A line start follows a one-unit terminator, so this is the line's own first unit.
        let openingLine = units.unitLimit(beforeUTF16Offset: lineStart)
        while scan.position < openingLine, scan.position < units.count {
            scan.consumeLine()
        }
        // A position past the line means it sits inside the frontmatter.
        return scan.openFence == nil && scan.position == openingLine && openingLine < units.count ? scan : nil
    }

    static func openingFenceNeedsClosing(
        in units: MarkdownFenceScanUnits, lineStart: Int, indentation: Indentation, afterTypingFence: Bool = false
    ) -> Bool {
        guard var scan = scanToOpeningLine(in: units, lineStart: lineStart, indentation: indentation)
        else { return false }
        let openingLine = scan.position
        scan.consumeLine()
        guard scan.openFence?.lineStart == openingLine else { return false }
        // From here on, judge closers against their own opening fence: an indented code line four or
        // more columns deeper cannot close the block this Enter opens.
        scan.closersStayWithinOpenerIndent = true
        if afterTypingFence { return scan.consumeRemainingLinesLeavesFenceUnbalanced() }
        while scan.position < units.count {
            if scan.consumeLine() { return false }
        }
        return true
    }

    static func frontmatterRange(in units: MarkdownFenceScanUnits) -> NSRange? {
        frontmatter(in: units)?.range
    }

    static func frontmatter(in units: MarkdownFenceScanUnits) -> MarkdownFrontmatter? {
        guard let block = units.leadingFrontmatter(), block.isClosed else { return nil }
        let contentStart = units.utf16Offset(ofUnit: block.contentStart)
        return MarkdownFrontmatter(
            format: block.marker == 0x2B ? .toml : .yaml,
            range: NSRange(0, units.utf16Offset(ofUnit: block.end)),
            contentRange: NSRange(contentStart, units.utf16Offset(ofUnit: block.closingLineStart) - contentStart)
        )
    }

    static func contextRange(in units: MarkdownFenceScanUnits, expanding range: NSRange,
                             indentation: Indentation) -> NSRange
    {
        var scan = MarkdownFenceLineScan(units: units, indentation: indentation)
        var start = range.location, end = NSMaxRange(range)
        if scan.frontmatterEnd > 0, range.length > 0 {
            let fmLen = units.utf16Offset(ofUnit: scan.frontmatterEnd)
            if start < fmLen {
                start = 0
                end = max(end, fmLen)
            }
        }
        let startLimit = units.unitLimit(beforeUTF16Offset: start)
        while scan.position < startLimit, scan.position < units.count {
            scan.consumeLine()
        }
        if let open = scan.openFence { start = units.utf16Offset(ofUnit: open.lineStart) }
        let endLimit = units.unitLimit(beforeUTF16Offset: end)
        while scan.position < endLimit, scan.position < units.count {
            scan.consumeLine()
        }
        if scan.openFence != nil {
            while scan.position < units.count {
                if scan.consumeLine() { break }
            }
            end = max(end, units.utf16Offset(ofUnit: scan.position))
        }
        return NSRange(start, max(0, end - start))
    }

    static func withScanUnits<Result>(of source: String, _ body: (MarkdownFenceScanUnits) -> Result) -> Result {
        if let res = source.utf8.withContiguousStorageIfAvailable({ body(MarkdownFenceScanUnits(
            utf8: $0,
            source: source
        )) }) {
            return res
        }
        let cf = source as NSString as CFString, len = CFStringGetLength(cf)
        if let ptr = CFStringGetCharactersPtr(cf) { return body(MarkdownFenceScanUnits(utf16: ptr, count: len)) }
        var buf = [UInt16](repeating: 0, count: len)
        return buf.withUnsafeMutableBufferPointer {
            CFStringGetCharacters(cf, CFRange(location: 0, length: len), $0.baseAddress!)
            return body(MarkdownFenceScanUnits(utf16: UnsafePointer($0.baseAddress!), count: len))
        }
    }
}
