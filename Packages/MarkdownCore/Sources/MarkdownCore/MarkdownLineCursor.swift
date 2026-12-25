import Foundation

struct MarkdownLineCursor {
    let units: [UInt16]
    let end: Int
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

    var nextNonspace: (offset: Int, column: Int) {
        var idx = offset
        var col = column
        while idx < end {
            let unit = units[idx]
            if unit == MarkdownUnit.space {
                col += 1
            } else if unit == MarkdownUnit.tab {
                col += 4 - col % 4
            } else {
                return (idx, col)
            }
            idx += 1
        }
        return (idx, col)
    }

    var indent: Int {
        nextNonspace.column - column
    }

    var isIndented: Bool {
        allowsIndentedCode && indent >= 4
    }

    var isBlank: Bool {
        nextNonspace.offset >= end
    }

    var current: UInt16? {
        unit(at: offset)
    }

    func unit(at index: Int) -> UInt16? {
        index < end ? units[index] : nil
    }

    mutating func advanceToNextNonspace() {
        let next = nextNonspace
        offset = next.offset
        column = next.column
        partiallyConsumedTab = false
    }

    mutating func advance(columns count: Int) {
        var remaining = count
        while remaining > 0, offset < end {
            if units[offset] == MarkdownUnit.tab {
                let toStop = 4 - column % 4
                if toStop > remaining { partiallyConsumedTab = true; column += remaining; return }
                partiallyConsumedTab = false; column += toStop; offset += 1; remaining -= toStop
            } else {
                partiallyConsumedTab = false; column += 1; offset += 1; remaining -= 1
            }
        }
    }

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

enum MarkdownUnit {
    static let tab: UInt16 = 0x09, lineFeed: UInt16 = 0x0A, carriageReturn: UInt16 = 0x0D
    static let space: UInt16 = 0x20, exclamation: UInt16 = 0x21, quote: UInt16 = 0x22
    static let hash: UInt16 = 0x23, dollar: UInt16 = 0x24, apostrophe: UInt16 = 0x27
    static let openParen: UInt16 = 0x28, closeParen: UInt16 = 0x29, asterisk: UInt16 = 0x2A
    static let plus: UInt16 = 0x2B, dash: UInt16 = 0x2D, dot: UInt16 = 0x2E, slash: UInt16 = 0x2F
    static let colon: UInt16 = 0x3A, semicolon: UInt16 = 0x3B, lessThan: UInt16 = 0x3C
    static let equals: UInt16 = 0x3D, greaterThan: UInt16 = 0x3E, question: UInt16 = 0x3F
    static let openBracket: UInt16 = 0x5B, backslash: UInt16 = 0x5C, closeBracket: UInt16 = 0x5D
    static let caret: UInt16 = 0x5E, underscore: UInt16 = 0x5F, backtick: UInt16 = 0x60
    static let openBrace: UInt16 = 0x7B, pipe: UInt16 = 0x7C, closeBrace: UInt16 = 0x7D
    static let tilde: UInt16 = 0x7E, byteOrderMark: UInt16 = 0xFEFF

    static func isSpaceOrTab(_ unit: UInt16?) -> Bool {
        unit == space || unit == tab
    }

    static func isASCIILetter(_ unit: UInt16) -> Bool {
        (0x41 ... 0x5A).contains(unit) || (0x61 ... 0x7A)
            .contains(unit)
    }

    static func isASCIIDigit(_ unit: UInt16) -> Bool {
        (0x30 ... 0x39).contains(unit)
    }

    static func isASCIIPunctuation(_ unit: UInt16) -> Bool {
        (0x21 ... 0x2F).contains(unit) || (0x3A ... 0x40).contains(unit)
            || (0x5B ... 0x60).contains(unit) || (0x7B ... 0x7E).contains(unit)
    }

    static func lowercased(_ unit: UInt16) -> UInt16 {
        (0x41 ... 0x5A).contains(unit) ? unit + 0x20 : unit
    }
}
