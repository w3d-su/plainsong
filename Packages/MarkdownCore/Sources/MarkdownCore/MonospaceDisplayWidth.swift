import Foundation

/// How many monospace cells text takes, as Format Table pads its cells. East Asian Wide
/// and Fullwidth characters (UAX #11) and emoji take two cells, marks and invisible format
/// characters none, and everything else one, East Asian Ambiguous punctuation such as
/// `’`, `—`, `…` and arrows included. Prettier and terminals count the same way. Counting
/// grapheme clusters keeps a flag, a skin-tone or ZWJ emoji sequence and a letter with a
/// combining accent at one glyph each.
enum MonospaceDisplayWidth {
    static func cells(in string: String) -> Int {
        string.reduce(0) { $0 + cells(of: $1) }
    }

    static func cells(of character: Character) -> Int {
        let scalars = character.unicodeScalars
        guard let first = scalars.first else { return 0 }
        switch first.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format:
            return 0
        default:
            break
        }
        if scalars.contains(where: \.properties.isEmojiPresentation)
            || first.properties.isEmoji && scalars.contains("\u{FE0F}")
        {
            return 2
        }
        return wideRanges.contains { $0.contains(first.value) } ? 2 : 1
    }

    /// The East Asian Wide and Fullwidth ranges outside emoji, which the emoji checks
    /// above cover. Unassigned code points between assigned wide ones count as wide, as
    /// UAX #11 defaults the CJK blocks.
    private static let wideRanges: [ClosedRange<UInt32>] = [
        0x1100 ... 0x115F, // Hangul Jamo leading consonants
        0x2329 ... 0x232A, // angle brackets
        0x2E80 ... 0x303E, // CJK radicals, Kangxi radicals, CJK symbols and punctuation
        0x3041 ... 0x3247, // kana, Bopomofo, Hangul compatibility Jamo, CJK strokes, enclosed CJK
        0x3250 ... 0x4DBF, // enclosed CJK, CJK compatibility, CJK Extension A
        0x4E00 ... 0xA4C6, // CJK unified ideographs, Yi
        0xA960 ... 0xA97C, // Hangul Jamo Extended-A
        0xAC00 ... 0xD7A3, // Hangul syllables
        0xF900 ... 0xFAFF, // CJK compatibility ideographs
        0xFE10 ... 0xFE19, // vertical forms
        0xFE30 ... 0xFE6B, // CJK compatibility forms, small form variants
        0xFF01 ... 0xFF60, // fullwidth forms
        0xFFE0 ... 0xFFE6, // fullwidth signs
        0x16FE0 ... 0x1B2FB, // ideographic symbols, Tangut, Khitan, kana supplements, Nüshu
        0x1F200 ... 0x1F265, // enclosed ideographic supplement
        0x20000 ... 0x3FFFD, // CJK Extensions B and later, compatibility supplement
    ]
}
