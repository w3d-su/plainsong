internal import SourceTextBuffers
import Foundation

/// The opening line of a fenced code block that is still open.
public struct MarkdownFence: Equatable, Sendable {
    public enum Marker: Equatable, Sendable { case backtick, tilde }
    public let marker: Marker, length: Int, openingLineStart: Int
    public init(marker: Marker, length: Int, openingLineStart: Int) {
        self.marker = marker; self.length = length; self.openingLineStart = openingLineStart
    }
}

/// A closed leading frontmatter block, in UTF-16 offsets of the source.
public struct MarkdownFrontmatter: Equatable, Sendable {
    public enum Format: Equatable, Sendable { case yaml, toml }
    public let format: Format, range: NSRange, contentRange: NSRange
    public init(format: Format, range: NSRange, contentRange: NSRange) {
        self.format = format; self.range = range; self.contentRange = contentRange
    }
}

/// Single shared CommonMark 0.31 §4.5 fence & frontmatter scanner for highlighting, editing, and completion.
public enum MarkdownFenceScanner {
    public enum Indentation: Sendable { case commonMark, anyWhitespace }

    public static func openFence(in source: String, before location: Int,
                                 indentation: Indentation = .commonMark) -> MarkdownFence?
    {
        location > 0 && !source.isEmpty ? withScanUnits(of: source) { openFence(
            in: $0,
            before: location,
            indentation: indentation
        ) } : nil
    }

    public static func frontmatterRange(in source: String) -> NSRange? {
        frontmatter(in: source)?.range
    }

    public static func frontmatter(in source: String) -> MarkdownFrontmatter? {
        source.isEmpty ? nil : withScanUnits(of: source) { frontmatter(in: $0) }
    }

    public static func contextRange(in source: String, expanding range: NSRange,
                                    indentation: Indentation = .commonMark) -> NSRange
    {
        !source.isEmpty && range.location != NSNotFound
            ? withScanUnits(of: source) { contextRange(in: $0, expanding: range, indentation: indentation) } : range
    }

    static func openFence(in units: MarkdownFenceScanUnits, before location: Int,
                          indentation: Indentation) -> MarkdownFence?
    {
        var scan = MarkdownFenceLineScan(units: units, indentation: indentation)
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
            if start < fmLen { start = 0; end = max(end, fmLen) }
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

struct MarkdownFenceScanUnits {
    struct Frontmatter {
        let marker: UInt16, openingEnd: Int, contentStart: Int, closingLineStart: Int, closingEnd: Int, end: Int
        var isClosed: Bool {
            closingLineStart < closingEnd
        }
    }

    private let utf8: UnsafePointer<UInt8>?, utf16: UnsafePointer<UInt16>?, source: String?, isPureASCII: Bool
    let count: Int

    init(utf8 bytes: UnsafeBufferPointer<UInt8>, source: String) {
        utf8 = bytes.baseAddress; utf16 = nil; self.source = source; count = bytes.count
        isPureASCII = plainsong_is_ascii(bytes.baseAddress, bytes.count)
    }

    init(utf16 units: UnsafePointer<UInt16>, count: Int) {
        utf8 = nil; utf16 = units; source = nil; self.count = count; isPureASCII = false
    }

    subscript(idx: Int) -> UInt16 {
        utf8.map { UInt16($0[idx]) } ?? utf16![idx]
    }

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

    func unitLimit(beforeUTF16Offset offset: Int) -> Int {
        guard offset > 0 else { return 0 }
        guard let source, !isPureASCII else { return min(offset, count) }
        guard offset <= source.utf16.count else { return count }
        return source.utf8.distance(
            from: source.utf8.startIndex,
            to: source.utf16.index(source.utf16.startIndex, offsetBy: offset - 1)
        ) + 1
    }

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

    func leadingFrontmatter() -> Frontmatter? {
        let bomLen = utf8.map { count >= 3 && $0[0] == 0xEF && $0[1] == 0xBB && $0[2] == 0xBF ? 3 : 0 }
            ?? (count >= 1 && utf16![0] == 0xFEFF ? 1 : 0)
        guard bomLen < count else { return nil }
        let marker = self[bomLen]
        guard marker == 0x2D || marker == 0x2B,
              let openingEnd = delimiterEnd(at: bomLen, marker: marker) else { return nil }
        let contentStart = fullLineEnd(terminatorAt: openingEnd)
        var lineStart = contentStart, nextLF = -1, nextCR = -1
        while lineStart < count {
            if let closingEnd = delimiterEnd(at: lineStart, marker: marker) {
                return .init(
                    marker: marker, openingEnd: openingEnd, contentStart: contentStart,
                    closingLineStart: lineStart, closingEnd: closingEnd, end: fullLineEnd(terminatorAt: closingEnd)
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
            end: count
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

struct MarkdownFenceLineScan {
    struct OpenFence { let marker: UInt16; let length: Int; let lineStart: Int }

    let units: MarkdownFenceScanUnits, frontmatterEnd: Int
    private let isCommonMark: Bool
    private(set) var position: Int, openFence: OpenFence?
    private var nextLF = -1, nextCR = -1

    init(units: MarkdownFenceScanUnits, indentation: MarkdownFenceScanner.Indentation) {
        self.units = units; isCommonMark = indentation == .commonMark
        let block = units.leadingFrontmatter()
        frontmatterEnd = block?.isClosed == true ? block!.end : 0; position = frontmatterEnd
    }

    @discardableResult
    mutating func consumeLine() -> Bool {
        let lineStart = position, count = units.count
        guard let runStart = fenceRunStart(at: lineStart) else {
            position = units.fullLineEnd(terminatorAt: units.nextTerminator(
                from: lineStart,
                nextLF: &nextLF,
                nextCR: &nextCR
            ))
            return false
        }
        let marker = units[runStart]
        var idx = runStart
        while idx < count, units[idx] == marker {
            idx += 1
        }
        let length = idx - runStart
        guard length >= 3 else {
            position = units.fullLineEnd(terminatorAt: units.nextTerminator(
                from: idx,
                nextLF: &nextLF,
                nextCR: &nextCR
            ))
            return false
        }
        var restBlank = true, restTick = false
        while idx < count, units[idx] != 0x0A, units[idx] != 0x0D {
            if units[idx] == 0x60 {
                restTick = true; restBlank = false
            } else if units[idx] != 0x20, units[idx] != 0x09 { restBlank = false }
            idx += 1
        }
        position = units.fullLineEnd(terminatorAt: idx)
        if let open = openFence {
            guard marker == open.marker, length >= open.length, restBlank else { return false }
            openFence = nil; return true
        }
        if marker == 0x7E || !restTick { openFence = OpenFence(marker: marker, length: length, lineStart: lineStart) }
        return false
    }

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
