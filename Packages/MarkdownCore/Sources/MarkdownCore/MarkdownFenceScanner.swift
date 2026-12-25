internal import SourceTextBuffers
import Foundation

/// The opening line of a fenced code block that is still open.
public struct MarkdownFence: Equatable, Sendable {
    public enum Marker: Equatable, Sendable { case backtick, tilde }

    public let marker: Marker
    /// Number of marker characters on the opening line; at least three.
    public let length: Int
    /// UTF-16 offset of the first character of the opening fence line.
    public let openingLineStart: Int

    public init(marker: Marker, length: Int, openingLineStart: Int) {
        self.marker = marker
        self.length = length
        self.openingLineStart = openingLineStart
    }
}

/// A closed leading frontmatter block, in UTF-16 offsets of the source.
public struct MarkdownFrontmatter: Equatable, Sendable {
    public enum Format: Equatable, Sendable { case yaml, toml }

    public let format: Format
    public let range: NSRange
    public let contentRange: NSRange

    public init(format: Format, range: NSRange, contentRange: NSRange) {
        self.format = format
        self.range = range
        self.contentRange = contentRange
    }
}

/// Single shared CommonMark 0.31 §4.5 fence & frontmatter scanner for highlighting, editing, and completion.
public enum MarkdownFenceScanner {
    public enum Indentation: Sendable {
        /// Up to three spaces before the marker run (CommonMark).
        case commonMark
        /// Any spaces and tabs (so fences inside list items count).
        case anyWhitespace
    }

    public static func openFence(
        in source: String, before location: Int, indentation: Indentation = .commonMark
    ) -> MarkdownFence? {
        guard location > 0, !source.isEmpty else { return nil }
        return withScanUnits(of: source) { openFence(in: $0, before: location, indentation: indentation) }
    }

    public static func frontmatterRange(in source: String) -> NSRange? {
        frontmatter(in: source)?.range
    }

    public static func frontmatter(in source: String) -> MarkdownFrontmatter? {
        guard !source.isEmpty else { return nil }
        return withScanUnits(of: source) { frontmatter(in: $0) }
    }

    public static func contextRange(
        in source: String, expanding range: NSRange, indentation: Indentation = .commonMark
    ) -> NSRange {
        guard !source.isEmpty, range.location != NSNotFound else { return range }
        return withScanUnits(of: source) { contextRange(in: $0, expanding: range, indentation: indentation) }
    }
}

extension MarkdownFenceScanner {
    static func openFence(
        in units: MarkdownFenceScanUnits, before location: Int, indentation: Indentation
    ) -> MarkdownFence? {
        var scan = MarkdownFenceLineScan(units: units, indentation: indentation)
        let limit = units.unitLimit(beforeUTF16Offset: location)
        while scan.position < limit, scan.position < units.count {
            scan.consumeLine()
        }
        return scan.openFence.map { units.publicFence($0) }
    }

    static func frontmatterRange(in units: MarkdownFenceScanUnits) -> NSRange? {
        frontmatter(in: units)?.range
    }

    static func frontmatter(in units: MarkdownFenceScanUnits) -> MarkdownFrontmatter? {
        guard let block = units.leadingFrontmatter(), block.isClosed else { return nil }
        let contentStart = units.utf16Offset(ofUnit: block.contentStart)
        let closingLineStart = units.utf16Offset(ofUnit: block.closingLineStart)
        return MarkdownFrontmatter(
            format: block.marker == 0x2B ? .toml : .yaml,
            range: NSRange(location: 0, length: units.utf16Offset(ofUnit: block.end)),
            contentRange: NSRange(location: contentStart, length: closingLineStart - contentStart)
        )
    }

    static func contextRange(
        in units: MarkdownFenceScanUnits, expanding range: NSRange, indentation: Indentation
    ) -> NSRange {
        var scan = MarkdownFenceLineScan(units: units, indentation: indentation)
        var start = range.location
        var end = NSMaxRange(range)
        if scan.frontmatterEnd > 0 {
            let fmLen = units.utf16Offset(ofUnit: scan.frontmatterEnd)
            if range.length > 0, start < fmLen {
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
        return NSRange(location: start, length: max(0, end - start))
    }

    static func withScanUnits<Result>(of source: String, _ body: (MarkdownFenceScanUnits) -> Result) -> Result {
        if let result = source.utf8.withContiguousStorageIfAvailable({ bytes in
            body(MarkdownFenceScanUnits(utf8: bytes, source: source))
        }) { return result }
        let string = source as NSString as CFString
        let length = CFStringGetLength(string)
        if let chars = CFStringGetCharactersPtr(string) {
            return body(MarkdownFenceScanUnits(utf16: chars, count: length))
        }
        var buffer = [UInt16](repeating: 0, count: length)
        return buffer.withUnsafeMutableBufferPointer { buf in
            CFStringGetCharacters(string, CFRange(location: 0, length: length), buf.baseAddress!)
            return body(MarkdownFenceScanUnits(utf16: UnsafePointer(buf.baseAddress!), count: length))
        }
    }
}

struct MarkdownFenceScanUnits {
    private let utf8: UnsafePointer<UInt8>?
    private let utf16: UnsafePointer<UInt16>?
    private let source: String?
    /// Pure ASCII native UTF-8 has 1:1 UTF-8 == UTF-16 offsets, bypassing stdlib breadcrumb rebuilds.
    private let isPureASCII: Bool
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

    subscript(index: Int) -> UInt16 {
        utf8.map { UInt16($0[index]) } ?? utf16![index]
    }

    var byteOrderMarkLength: Int {
        if let utf8 { return count >= 3 && utf8[0] == 0xEF && utf8[1] == 0xBB && utf8[2] == 0xBF ? 3 : 0 }
        return count >= 1 && utf16![0] == 0xFEFF ? 1 : 0
    }

    func firstIndex(of value: UInt8, from start: Int, before end: Int) -> Int {
        guard start < end else { return end }
        if let utf8 {
            guard let found = memchr(utf8 + start, Int32(value), end - start) else { return end }
            return UnsafeRawPointer(utf8).distance(to: UnsafeRawPointer(found))
        }
        let bytes = UnsafeRawPointer(utf16!)
        let byteCount = end * 2
        var byteOffset = start * 2
        while byteOffset < byteCount {
            guard let found = memchr(bytes + byteOffset, Int32(value), byteCount - byteOffset) else { return end }
            let unitIndex = bytes.distance(to: UnsafeRawPointer(found)) / 2
            if utf16![unitIndex] == UInt16(value) { return unitIndex }
            byteOffset = (unitIndex + 1) * 2
        }
        return end
    }

    func stringIndex(at unit: Int, in text: String) -> String.Index {
        source != nil ? text.utf8.index(text.startIndex, offsetBy: unit) : text.utf16.index(
            text.startIndex,
            offsetBy: unit
        )
    }

    func unitLimit(beforeUTF16Offset offset: Int) -> Int {
        guard offset > 0 else { return 0 }
        guard let source, !isPureASCII else { return min(offset, count) }
        let utf16 = source.utf16
        guard offset <= utf16.count else { return count }
        let index = utf16.index(utf16.startIndex, offsetBy: offset - 1)
        return source.utf8.distance(from: source.utf8.startIndex, to: index) + 1
    }

    func utf16Offset(ofUnit unit: Int) -> Int {
        guard let source, !isPureASCII else { return unit }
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

    func fullLineEnd(terminatorAt terminator: Int) -> Int {
        guard terminator < count else { return count }
        return (terminator + 1 < count && self[terminator] == 0x0D && self[terminator + 1] == 0x0A)
            ? terminator + 2 : terminator + 1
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
        var nextLF = -1
        var nextCR = -1
        while lineStart < count {
            if let closingEnd = delimiterEnd(at: lineStart, marker: marker) {
                return .init(
                    marker: marker, openingEnd: openingEnd, contentStart: contentStart,
                    closingLineStart: lineStart, closingEnd: closingEnd, end: fullLineEnd(terminatorAt: closingEnd)
                )
            }
            if nextLF < lineStart { nextLF = firstIndex(of: 0x0A, from: lineStart, before: count) }
            if nextCR < lineStart { nextCR = firstIndex(of: 0x0D, from: lineStart, before: count) }
            lineStart = fullLineEnd(terminatorAt: min(nextLF, nextCR))
        }
        return .init(
            marker: marker, openingEnd: openingEnd, contentStart: contentStart,
            closingLineStart: count, closingEnd: count, end: count
        )
    }

    private func delimiterEnd(at start: Int, marker: UInt16) -> Int? {
        guard count - start >= 3, self[start] == marker, self[start + 1] == marker, self[start + 2] == marker else {
            return nil
        }
        var index = start + 3
        while index < count, self[index] == 0x20 || self[index] == 0x09 {
            index += 1
        }
        return index == count || self[index] == 0x0A || self[index] == 0x0D ? index : nil
    }
}

struct MarkdownFenceLineScan {
    struct OpenFence { let marker: UInt16; let length: Int; let lineStart: Int }
    struct Frontmatter {
        let marker: UInt16; let openingEnd: Int; let contentStart: Int
        let closingLineStart: Int; let closingEnd: Int; let end: Int
        var isClosed: Bool {
            closingLineStart < closingEnd
        }
    }

    let units: MarkdownFenceScanUnits
    private let isCommonMark: Bool
    private(set) var position = 0
    private(set) var openFence: OpenFence?
    let frontmatter: Frontmatter?
    var frontmatterEnd: Int {
        frontmatter?.end ?? 0
    }

    private var nextLF = -1
    private var nextCR = -1

    init(units: MarkdownFenceScanUnits, indentation: MarkdownFenceScanner.Indentation) {
        self.units = units
        isCommonMark = indentation == .commonMark
        let block = units.leadingFrontmatter()
        frontmatter = block?.isClosed == true ? block : nil
        position = frontmatterEnd
    }

    @discardableResult
    mutating func consumeLine() -> Bool {
        let lineStart = position
        let count = units.count
        guard let runStart = fenceRunStart(at: lineStart) else {
            position = units.fullLineEnd(terminatorAt: nextTerminator(from: lineStart))
            return false
        }
        let marker = units[runStart]
        var index = runStart
        while index < count, units[index] == marker {
            index += 1
        }
        let length = index - runStart
        guard length >= 3 else {
            position = units.fullLineEnd(terminatorAt: nextTerminator(from: index))
            return false
        }
        var restIsBlank = true
        var restHasBacktick = false
        while index < count {
            let unit = units[index]
            if unit == 0x0A || unit == 0x0D { break }
            if unit == 0x60 {
                restHasBacktick = true
                restIsBlank = false
            } else if unit != 0x20, unit != 0x09 {
                restIsBlank = false
            }
            index += 1
        }
        position = units.fullLineEnd(terminatorAt: index)
        if let open = openFence {
            guard marker == open.marker, length >= open.length, restIsBlank else { return false }
            openFence = nil
            return true
        }
        if marker == 0x7E || !restHasBacktick {
            openFence = OpenFence(marker: marker, length: length, lineStart: lineStart)
        }
        return false
    }

    private func fenceRunStart(at lineStart: Int) -> Int? {
        var index = lineStart
        var spaces = 0
        while index < units.count {
            let unit = units[index]
            if unit == 0x60 || unit == 0x7E { return !isCommonMark || spaces <= 3 ? index : nil }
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
        if nextLF < start { nextLF = units.firstIndex(of: 0x0A, from: start, before: units.count) }
        if nextCR < start { nextCR = units.firstIndex(of: 0x0D, from: start, before: units.count) }
        return min(nextLF, nextCR)
    }
}
