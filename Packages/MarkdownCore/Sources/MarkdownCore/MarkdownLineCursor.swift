import Foundation

extension UInt16 {
    var isSpaceOrTab: Bool {
        self == 0x20 || self == 0x09
    }

    var isASCIILetter: Bool {
        (0x41 ... 0x5A).contains(self) || (0x61 ... 0x7A).contains(self)
    }

    var isASCIIDigit: Bool {
        (0x30 ... 0x39).contains(self)
    }

    var isASCIIPunctuation: Bool {
        (0x21 ... 0x2F).contains(self) || (0x3A ... 0x40).contains(self)
            || (0x5B ... 0x60).contains(self) || (0x7B ... 0x7E).contains(self)
    }

    var asciiLowercased: UInt16 {
        (0x41 ... 0x5A).contains(self) ? self + 0x20 : self
    }
}

extension UInt32 {
    var hexDigitValue: UInt32? {
        switch self {
        case 0x30 ... 0x39: self - 0x30
        case 0x41 ... 0x46: self - 0x41 + 10
        case 0x61 ... 0x66: self - 0x61 + 10
        default: nil
        }
    }
}

extension [UInt16] {
    func skipSpaces(from start: Int, to end: Int, includeLF: Bool = false) -> Int {
        self[start ..< end].firstIndex { !$0.isSpaceOrTab && (!includeLF || $0 != 0x0A) } ?? end
    }

    func runEnd(from start: Int, to end: Int? = nil) -> Int {
        let limit = end ?? count, target = self[start]
        return self[start ..< limit].firstIndex { $0 != target } ?? limit
    }

    func hasPrefix(_ target: [UInt16], at index: Int) -> Bool {
        index + target.count <= count && self[index ..< index + target.count].elementsEqual(target)
    }

    func containsASCIIFolded(_ needle: [UInt16], from start: Int, to end: Int) -> Bool {
        guard !needle.isEmpty, end - start >= needle.count else { return false }
        let first = needle[0].asciiLowercased
        return (start ... (end - needle.count)).contains { off in
            self[off].asciiLowercased == first
                && (1 ..< needle.count).allSatisfy { self[off + $0].asciiLowercased == needle[$0].asciiLowercased }
        }
    }
}

extension Array {
    func lowerBound(where predicate: (Element) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let mid = low + (high - low) / 2
            if predicate(self[mid]) { high = mid } else { low = mid + 1 }
        }
        return low
    }
}

extension NSRange {
    init(_ loc: Int, _ len: Int) {
        self.init(location: loc, length: len)
    }
}

extension NSString {
    func slice(_ loc: Int, _ len: Int) -> String {
        substring(with: NSRange(location: loc, length: len))
    }
}

/// A position on one source line in UTF-16 units and CommonMark columns (tab stops of
/// four), as `MarkdownParagraphScanner` consumes container prefixes. It follows
/// commonmark.js: a tab can be consumed partly when a container takes fewer columns
/// than the tab spans.
struct MarkdownLineCursor {
    let units: [UInt16], end: Int, allowsIndentedCode: Bool
    var offset: Int, column = 0

    var nextNonspace: (offset: Int, column: Int) {
        var idx = offset, col = column
        while idx < end {
            if units[idx] == 0x20 { col += 1 } else if units[idx] == 0x09 { col += 4 - col % 4 } else { break }
            idx += 1
        }
        return (idx, col)
    }

    /// Indented four or more columns where that makes indented code.
    var isIndented: Bool {
        allowsIndentedCode && nextNonspace.column - column >= 4
    }

    /// Only spaces and tabs remain on the line.
    var isBlank: Bool {
        nextNonspace.offset >= end
    }

    var current: UInt16? {
        offset < end ? units[offset] : nil
    }

    /// Consumes `count` columns; a tab wider than what is left is consumed partly.
    mutating func advance(columns count: Int) {
        var rem = count
        while rem > 0, offset < end {
            if units[offset] == 0x09 {
                let toStop = 4 - column % 4
                if toStop > rem {
                    column += rem
                    return
                }
                column += toStop
                offset += 1
                rem -= toStop
            } else {
                column += 1
                offset += 1
                rem -= 1
            }
        }
    }
}

/// Shared CommonMark HTML open/closing tag and attribute scanner over UTF-16 code units.
enum MarkdownHTMLScanner {
    static func tagEnd(
        in units: [UInt16], afterLessThan start: Int, to end: Int,
        allowsNewline: Bool, findQuote: (UInt16, Int) -> Int?
    ) -> Int? {
        guard start < end else { return nil }
        let isClosing = units[start] == 0x2F
        var cur = isClosing ? start + 1 : start
        guard cur < end, units[cur].isASCIILetter else { return nil }
        cur = units[cur ..< end].firstIndex { !($0.isASCIILetter || $0.isASCIIDigit || $0 == 0x2D) } ?? end
        if isClosing {
            cur = units.skipSpaces(from: cur, to: end, includeLF: allowsNewline)
            return cur < end && units[cur] == 0x3E ? cur + 1 : nil
        }
        while true {
            let spacesStart = cur
            cur = units.skipSpaces(from: cur, to: end, includeLF: allowsNewline)
            guard cur < end else { return nil }
            if units[cur] == 0x3E { return cur + 1 }
            if units[cur] == 0x2F { return cur + 1 < end && units[cur + 1] == 0x3E ? cur + 2 : nil }
            guard cur > spacesStart,
                  let attrEnd = attributeEnd(
                      in: units,
                      at: cur,
                      to: end,
                      allowsNewline: allowsNewline,
                      findQuote: findQuote
                  )
            else { return nil }
            cur = attrEnd
        }
    }

    private static func attributeEnd(
        in units: [UInt16], at start: Int, to end: Int, allowsNewline: Bool, findQuote: (UInt16, Int) -> Int?
    ) -> Int? {
        let first = units[start]
        guard first.isASCIILetter || first == 0x5F || first == 0x3A else { return nil }
        let cur: Int = units[(start + 1) ..< end].firstIndex {
            !($0.isASCIILetter || $0.isASCIIDigit || $0 == 0x2D || $0 == 0x5F || $0 == 0x2E || $0 == 0x3A)
        } ?? end
        var valStart = units.skipSpaces(from: cur, to: end, includeLF: allowsNewline)
        guard valStart < end, units[valStart] == 0x3D else { return cur }
        valStart = units.skipSpaces(from: valStart + 1, to: end, includeLF: allowsNewline)
        guard valStart < end else { return nil }
        let quote = units[valStart]
        if quote == 0x22 || quote == 0x27 { return findQuote(quote, valStart + 1).map { $0 + 1 } }
        let valEnd: Int = units[valStart ..< end].firstIndex {
            $0
                .isSpaceOrTab || $0 == 0x0A || $0 == 0x22 || $0 == 0x27 || $0 == 0x3D || $0 == 0x3C || $0 == 0x3E ||
                $0 ==
                0x60
        } ?? end
        return valEnd > valStart ? valEnd : nil
    }
}
