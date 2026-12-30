@testable import MarkdownCore
import XCTest

/// Compares the matcher with `ReferenceTextSearch`, a slow and direct reading of its contract, and
/// checks the assumptions its shortcuts make about Foundation on the running system.
final class TextSearchReferenceTests: XCTestCase {
    private static let alphabets: [[String]] = [
        ["a", "b", "A", "B", "x", " ", ".", "_", "1", "\n"],
        ["the", " ", "cat", "Cat", "category", "-", "42", "foo_bar", "\n", "\r\n", "\r"],
        ["我", "喜歡", "中文", "平明", "歌", "使用", "Swift", "開發", "，", "。", " ", "\r\n"],
        ["あ", "が", "か\u{3099}", "カ", "ガ", "ｶ", "ﾞ", "ー", "東京都", "、", "\n"],
        ["한", "국어", "\u{1112}\u{1161}\u{11AB}", " ", "\n", "a"],
        ["é", "e\u{301}", "e", "E", "É", "\u{301}", ".", " ", "\r"],
        ["ß", "ss", "SS", "ı", "İ", "i", "I", "ſ", "s", "\u{212A}", "k", "ﬁ", "fi", "ﬄ", " "],
        // Only complete joiner sequences: around a stray U+200D Foundation's composed ranges
        // overlap ("a\u{200D}a" gives {0, 3} and {2, 1}), so there is no single right preview.
        ["👨\u{200D}👩\u{200D}👧", "👩", "🙂", "❤️", "❤", "🇹🇼", "👍🏽", "👍", "✅", " ", "a", "\n"],
        ["１", "1", "٣", "3", "Ａ", "a", "ａ", "①", "½", "²", "2", " ", "Ⅷ", "\n"],
        ["\u{F900}", "\u{8C48}", "\u{F9D0}", "\u{985E}", "\u{2F800}", "\u{4E3D}", "\u{20BB7}", "吉", "。", "\n"],
        ["ไทย", "ภาษา", "ไ", "ລາວ", "ខ្មែរ", "မြန်မာ", " ", "a", "\n"],
        ["क", "\u{94D}", "\u{E3A}", "z", "a", "1", " ", "\n"],
        ["\u{FEFF}", "\u{200B}", "\u{200C}", "\u{AD}", "a", "B", "中", "\u{FE0F}", " ", "\n"],
        ["\u{2028}", "\u{85}", "\u{B}", "\r", "\n", "\r\n", "a", "中"],
        ["“", "”", "—", "…", "it", "’s", "It", " ", "x", "\n", "\u{37E}", ";", "\u{1FEF}", "`"],
    ]

    func testGeneratedTextsMatchTheReferenceSearch() {
        var generator = SeededGenerator(seed: 20_261_230)
        var matchCount = 0
        for (index, alphabet) in Self.alphabets.enumerated() {
            for round in 0 ..< 60 {
                // Foundation behaves differently from 65 units on, so cover both sides of that.
                let text = Self.text(from: alphabet, length: round.isMultiple(of: 2) ? 120 : 30, using: &generator)
                let pattern = Self.pattern(from: text, alphabet: alphabet, using: &generator)
                // A document from the editor is a bridged `NSString`, not a native string.
                let searched = round.isMultiple(of: 3) ? Self.utf16Backed(text) : text
                for sensitivity in TextSearchCaseSensitivity.allCases {
                    for wholeWord in [false, true] {
                        let query = TextSearchQuery(
                            pattern: pattern,
                            caseSensitivity: sensitivity,
                            wholeWord: wholeWord
                        )
                        let limit = round.isMultiple(of: 5) ? 2 : 500
                        let context = round.isMultiple(of: 4) ? 3 : 40
                        let expected = ReferenceTextSearch(text: searched, query: query, contextGraphemes: context)
                            .matches(limit: limit)
                        let actual = TextSearchEngine.matches(
                            in: searched,
                            query: query,
                            limit: limit,
                            previewContextGraphemes: context
                        )
                        matchCount += expected.count
                        XCTAssertEqual(
                            actual.map(ExactMatch.init),
                            expected.map(ExactMatch.init),
                            "alphabet \(index), round \(round), \(query), text \(text.debugDescription)"
                        )
                    }
                }
            }
        }
        XCTAssertGreaterThan(matchCount, 5000, "the generated patterns should mostly match")
    }

    /// The bridged string and UTF-16 storage give different answers here, so searching a copy of
    /// the text instead of the text itself would silently add matches.
    func testOtherDigitsAreFoundOnlyWhereFoundationFindsThemInTheTextItself() {
        for symbol in ["²", "２", "٢", "②"] {
            for padding in [4, 200] {
                let native = String(repeating: "é", count: padding) + symbol + " end"
                for text in [native, Self.utf16Backed(native)] {
                    let source = text as NSString
                    let whole = NSRange(location: 0, length: source.length)
                    let found = source.range(of: "2", options: [.caseInsensitive], range: whole)
                    let matches = TextSearchEngine.matches(in: text, query: TextSearchQuery(pattern: "2"), limit: 10)
                    XCTAssertEqual(
                        matches.map(\.range),
                        found.location == NSNotFound ? [] : [found],
                        "\(symbol) after \(padding) letters"
                    )
                }
            }
        }
    }

    /// `neverMatchesASCII` skips the search altogether, so every scalar it names is checked against
    /// every ASCII character, alone and between letters that would match if it were ignored.
    func testScalarsThatNeverMatchASCIIAreNeverFoundByFoundation() {
        // Digits of other scripts match only up to 64 units, so those need a short text.
        let alphanumerics = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz" as NSString
        let everyCharacter = String(String.UnicodeScalarView((UInt8(0) ..< 128).map(Unicode.Scalar.init)))
        let everything = everyCharacter + "ss SS ff fi fl ffi ffl st" as NSString
        XCTAssertLessThanOrEqual(alphanumerics.length, 64)
        XCTAssertGreaterThan(everything.length, 64)

        var checked = 0
        for value in UInt32(0x80) ... 0x10FFFF {
            guard let scalar = Unicode.Scalar(value) else { continue }
            let alone = String(scalar)
            guard TextSearchASCIIFastPath.neverMatchesASCII(alone) else { continue }
            checked += 1
            for options in [NSString.CompareOptions(), [.caseInsensitive]] {
                let found = alphanumerics.range(of: alone, options: options).location != NSNotFound
                    || everything.range(of: alone, options: options).location != NSNotFound
                    || alphanumerics.range(of: "a\(alone)b", options: options).location != NSNotFound
                XCTAssertFalse(found, "U+\(String(value, radix: 16)) matches ASCII text")
            }
        }
        // Hiragana, Katakana, Han with extension A, and Hangul syllables.
        XCTAssertEqual(checked, 86 + 90 + 6592 + 20992 + 11172)
        for pattern in ["abc", "ß", "ﬁ", "\u{212A}", "２", "²", "é", "\u{F900}", "\u{3099}", "。"] {
            XCTAssertFalse(TextSearchASCIIFastPath.neverMatchesASCII(pattern), pattern)
        }
    }

    /// Printable ASCII skips Foundation's composed ranges, which is only right while nothing next to
    /// it, or up to four units before it, takes it in. So put every other character there.
    func testComposedRangesAroundASCIIAreFoundations() {
        for value in UInt32(0x80) ... 0xFFFF {
            guard let scalar = Unicode.Scalar(value) else { continue }
            let storage = "z\(scalar)a1b c" as NSString
            for location in 0 ..< storage.length {
                var cache = TextSearchComposedSequenceCache(storage: storage, instrumentation: nil)
                let range = cache.range(containing: location)
                if range != storage.rangeOfComposedCharacterSequence(at: location) {
                    XCTFail("U+\(String(value, radix: 16)) at \(location): \(range)")
                }
            }
        }
    }

    private static func text(
        from alphabet: [String],
        length: Int,
        using generator: inout SeededGenerator
    ) -> String {
        var text = ""
        while true {
            let piece = alphabet[Int.random(in: 0 ..< alphabet.count, using: &generator)]
            guard text.utf16.count + piece.utf16.count <= length else { return text }
            text += piece
        }
    }

    private static func pattern(
        from text: String,
        alphabet: [String],
        using generator: inout SeededGenerator
    ) -> String {
        guard Int.random(in: 0 ..< 4, using: &generator) > 0 else {
            return alphabet[Int.random(in: 0 ..< alphabet.count, using: &generator)]
        }
        let scalars = Array(text.unicodeScalars)
        let start = Int.random(in: 0 ..< scalars.count, using: &generator)
        let end = min(scalars.count, start + Int.random(in: 1 ... 4, using: &generator))
        var pattern = String.UnicodeScalarView()
        pattern.append(contentsOf: scalars[start ..< end])
        return switch Int.random(in: 0 ..< 6, using: &generator) {
        case 0: String(pattern).uppercased()
        case 1: String(pattern).decomposedStringWithCanonicalMapping
        case 2: String(pattern).precomposedStringWithCanonicalMapping
        default: String(pattern)
        }
    }

    private static func utf16Backed(_ text: String) -> String {
        NSString(characters: Array(text.utf16), length: text.utf16.count) as String
    }
}

/// A match with its preview compared unit by unit: `String` equality would accept another
/// normalization of the same text.
private struct ExactMatch: Equatable {
    let range: NSRange
    let line: Int
    let preview: [UInt16]
    let previewMatchRange: NSRange

    init(_ match: TextSearchMatch) {
        range = match.range
        line = match.line
        preview = Array(match.preview.utf16)
        previewMatchRange = match.previewMatchRange
    }
}

/// The search contract without shortcuts: ask Foundation for each match in the text itself, judge
/// whole words by scanning, and count lines and graphemes from the start each time. For texts up
/// to 128 units, which one segmentation window covers.
private struct ReferenceTextSearch {
    private let text: NSString
    private let units: [UInt16]
    private let query: TextSearchQuery
    private let options: NSString.CompareOptions
    private let contextGraphemes: Int
    /// Where each composed character sequence starts, and the end of the text.
    private let boundaries: [Int]
    private let wordBoundaries: Set<Int>

    init(text: String, query: TextSearchQuery, contextGraphemes: Int) {
        let source = text as NSString
        precondition(source.length <= 128)
        self.text = source
        units = Array(text.utf16)
        self.query = query
        self.contextGraphemes = contextGraphemes
        let ignoresCase = switch query.caseSensitivity {
        case .sensitive: false
        case .insensitive: true
        case .smart: !query.pattern.unicodeScalars.contains {
                $0.properties.isUppercase || $0.properties.generalCategory == .titlecaseLetter
            }
        }
        options = ignoresCase ? [.caseInsensitive] : []
        var starts = [0]
        while let start = starts.last, start < source.length {
            starts.append(NSMaxRange(source.rangeOfComposedCharacterSequence(at: start)))
        }
        boundaries = starts
        wordBoundaries = query.wholeWord ? Self.wordBoundaries(in: source) : []
    }

    func matches(limit: Int) -> [TextSearchMatch] {
        guard !query.pattern.contains(where: \.isNewline) else { return [] }
        var matches: [TextSearchMatch] = []
        var start = 0
        while matches.count < limit, start < text.length {
            let rest = NSRange(location: start, length: text.length - start)
            let found = text.range(of: query.pattern, options: options, range: rest)
            guard found.location != NSNotFound else { break }
            if query.wholeWord, !isWholeWord(found) {
                start = boundaries.first { $0 > found.location } ?? text.length
            } else {
                matches.append(match(at: found))
                start = found.location + max(found.length, 1)
            }
        }
        return matches
    }

    private func isWholeWord(_ range: NSRange) -> Bool {
        let end = NSMaxRange(range)
        guard range.length > 0, boundaries.contains(range.location), boundaries.contains(end) else { return false }
        return isWordEdge(range.location, outside: range.location - 1, inside: range.location)
            && isWordEdge(end, outside: end, inside: end - 1)
    }

    private func isWordEdge(_ edge: Int, outside: Int, inside: Int) -> Bool {
        guard outside >= 0, outside < text.length else { return true }
        let outer = scalars(around: outside)
        guard TextSearchWordBoundary.isWordCharacter(in: String(outer)) else { return true }
        let segmented = (Array(outer) + Array(scalars(around: inside)))
            .contains(where: TextSearchWordBoundary.usesWordSegmentation)
        return segmented && wordBoundaries.contains(edge)
    }

    private func scalars(around location: Int) -> String.UnicodeScalarView {
        text.substring(with: text.rangeOfComposedCharacterSequence(at: location)).unicodeScalars
    }

    private static func wordBoundaries(in text: NSString) -> Set<Int> {
        let whole = CFRange(location: 0, length: text.length)
        let unit = kCFStringTokenizerUnitWordBoundary
        guard let tokenizer = CFStringTokenizerCreate(nil, text, whole, unit, nil) else { return [] }
        var boundaries: Set = [0, text.length]
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let token = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            boundaries.formUnion([token.location, token.location + token.length])
        }
        return boundaries
    }

    private func match(at range: NSRange) -> TextSearchMatch {
        var line = 1, lineStart = 0
        for (index, unit) in units.enumerated().prefix(range.location) {
            let endsLine = unit == 10 || (unit == 13 && (index + 1 == units.count || units[index + 1] != 10))
            if endsLine { line += 1; lineStart = index + 1 }
        }
        let isLineBreak = { (unit: UInt16) in unit == 10 || unit == 13 }
        let lineEnd = units[lineStart...].firstIndex(where: isLineBreak) ?? units.count

        // Whole graphemes around the match, then up to `contextGraphemes` more on each side.
        let end = NSMaxRange(range)
        let before = boundaries.filter { $0 >= lineStart && $0 <= range.location }.suffix(contextGraphemes + 1)
        let after = boundaries.filter { $0 >= end && $0 <= lineEnd }.prefix(contextGraphemes + 1)
        let left = before.first ?? lineStart, right = after.last ?? lineEnd
        let leading = left > lineStart ? "…" : ""
        let preview = leading + text.substring(with: NSRange(location: left, length: right - left))
            + (right < lineEnd ? "…" : "")
        let location = leading.utf16.count + range.location - left
        return TextSearchMatch(
            range: range,
            line: line,
            preview: preview,
            previewMatchRange: NSRange(location: location, length: range.length)
        )
    }
}
