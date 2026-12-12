import Foundation

/// A position on one source line in UTF-16 units and CommonMark columns (tab stops of
/// four), as `MarkdownParagraphScanner` consumes container prefixes. It follows
/// commonmark.js: a tab can be consumed partly when a container takes fewer columns
/// than the tab spans.
struct MarkdownLineCursor {
    let units: [UInt16]
    /// End of the line's content, before its terminator.
    let end: Int
    /// Whether four columns of indentation start indented code. MDX turns indented code
    /// off, and with it the limit on indentation before any block or container marker.
    let allowsIndentedCode: Bool
    var offset: Int
    var column = 0
    var partiallyConsumedTab = false

    init(units: [UInt16], start: Int, end: Int, allowsIndentedCode: Bool = true) {
        self.units = units
        self.end = end
        self.allowsIndentedCode = allowsIndentedCode
        offset = start
    }

    /// The first unit at or after `offset` that is not a space or tab, and its column.
    var nextNonspace: (offset: Int, column: Int) {
        var index = offset
        var columns = column
        while index < end {
            switch units[index] {
            case MarkdownUnit.space:
                columns += 1
            case MarkdownUnit.tab:
                columns += 4 - columns % 4
            default:
                return (index, columns)
            }
            index += 1
        }
        return (index, columns)
    }

    /// Columns of whitespace between the cursor and the next non-space unit.
    var indent: Int {
        nextNonspace.column - column
    }

    /// Indented four or more columns where that makes indented code.
    var isIndented: Bool {
        allowsIndentedCode && indent >= 4
    }

    /// Only spaces and tabs remain on the line.
    var isBlank: Bool {
        nextNonspace.offset >= end
    }

    func unit(at index: Int) -> UInt16? {
        index < end ? units[index] : nil
    }

    var current: UInt16? {
        unit(at: offset)
    }

    mutating func advanceToNextNonspace() {
        let next = nextNonspace
        offset = next.offset
        column = next.column
        partiallyConsumedTab = false
    }

    /// Consumes `count` columns; a tab wider than what is left is consumed partly.
    mutating func advance(columns count: Int) {
        var remaining = count
        while remaining > 0, offset < end {
            if units[offset] == MarkdownUnit.tab {
                let toTabStop = 4 - column % 4
                if toTabStop > remaining {
                    partiallyConsumedTab = true
                    column += remaining
                    return
                }
                partiallyConsumedTab = false
                column += toTabStop
                offset += 1
                remaining -= toTabStop
            } else {
                partiallyConsumedTab = false
                column += 1
                offset += 1
                remaining -= 1
            }
        }
    }

    /// Consumes `count` units; a tab moves the column to its tab stop.
    mutating func advance(characters count: Int) {
        var remaining = count
        while remaining > 0, offset < end {
            column += units[offset] == MarkdownUnit.tab ? 4 - column % 4 : 1
            offset += 1
            partiallyConsumedTab = false
            remaining -= 1
        }
    }
}

/// UTF-16 code units the line-break scanners compare against.
enum MarkdownUnit {
    static let tab: UInt16 = 0x09
    static let lineFeed: UInt16 = 0x0A
    static let carriageReturn: UInt16 = 0x0D
    static let space: UInt16 = 0x20
    static let exclamation: UInt16 = 0x21
    static let quote: UInt16 = 0x22
    static let hash: UInt16 = 0x23
    static let dollar: UInt16 = 0x24
    static let apostrophe: UInt16 = 0x27
    static let openParen: UInt16 = 0x28
    static let closeParen: UInt16 = 0x29
    static let asterisk: UInt16 = 0x2A
    static let plus: UInt16 = 0x2B
    static let dash: UInt16 = 0x2D
    static let dot: UInt16 = 0x2E
    static let slash: UInt16 = 0x2F
    static let colon: UInt16 = 0x3A
    static let semicolon: UInt16 = 0x3B
    static let lessThan: UInt16 = 0x3C
    static let equals: UInt16 = 0x3D
    static let greaterThan: UInt16 = 0x3E
    static let question: UInt16 = 0x3F
    static let openBracket: UInt16 = 0x5B
    static let backslash: UInt16 = 0x5C
    static let closeBracket: UInt16 = 0x5D
    static let caret: UInt16 = 0x5E
    static let underscore: UInt16 = 0x5F
    static let backtick: UInt16 = 0x60
    static let openBrace: UInt16 = 0x7B
    static let pipe: UInt16 = 0x7C
    static let closeBrace: UInt16 = 0x7D
    static let tilde: UInt16 = 0x7E
    static let byteOrderMark: UInt16 = 0xFEFF

    static func isSpaceOrTab(_ unit: UInt16?) -> Bool {
        unit == space || unit == tab
    }

    static func isASCIILetter(_ unit: UInt16) -> Bool {
        (0x41 ... 0x5A).contains(unit) || (0x61 ... 0x7A).contains(unit)
    }

    static func isASCIIDigit(_ unit: UInt16) -> Bool {
        (0x30 ... 0x39).contains(unit)
    }

    /// CommonMark's ASCII punctuation, the characters a backslash escapes.
    static func isASCIIPunctuation(_ unit: UInt16) -> Bool {
        (0x21 ... 0x2F).contains(unit) || (0x3A ... 0x40).contains(unit)
            || (0x5B ... 0x60).contains(unit) || (0x7B ... 0x7E).contains(unit)
    }

    static func lowercased(_ unit: UInt16) -> UInt16 {
        (0x41 ... 0x5A).contains(unit) ? unit + 0x20 : unit
    }
}
