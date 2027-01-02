internal import SourceTextBuffers
import Foundation

enum TextSearchASCIIFastPath {
    /// Whether Foundation can never find `pattern` in pure ASCII text, whatever the options. One
    /// scalar without an ASCII equivalent is enough. Only ranges that a test checks one by one
    /// belong here: Foundation does find some other scalars in ASCII text, such as `ſ`, the Kelvin
    /// sign and the Greek question mark.
    static func neverMatchesASCII(_ pattern: String) -> Bool {
        pattern.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3041 ... 0x3096, // Hiragana
                 0x30A1 ... 0x30FA, // Katakana
                 0x3400 ... 0x4DBF, 0x4E00 ... 0x9FFF, // Han
                 0xAC00 ... 0xD7A3: // Hangul syllables
                true
            default:
                false
            }
        }
    }

    static func supportsMixedText(_ text: String, caseSensitive: Bool) -> Bool {
        // Classifying a symbol normalizes it, so each distinct one is classified only once.
        var transparentSymbols: Set<Unicode.Scalar> = []
        for scalar in text.unicodeScalars where scalar.value >= 0x80 && !transparentSymbols.contains(scalar) {
            guard isTransparentSymbol(scalar, caseSensitive: caseSensitive) else { return false }
            transparentSymbols.insert(scalar)
        }
        return true
    }

    private static func isTransparentSymbol(
        _ scalar: Unicode.Scalar,
        caseSensitive: Bool
    ) -> Bool {
        switch scalar.properties.generalCategory {
        case .otherSymbol:
            break
        default:
            return false
        }
        guard !scalar.properties.isDefaultIgnorableCodePoint else { return false }

        let source = String(scalar)
        let comparable = caseSensitive
            ? source.decomposedStringWithCanonicalMapping
            : source.folding(options: [.caseInsensitive], locale: nil)
            .decomposedStringWithCompatibilityMapping
        return !comparable.isEmpty
            && comparable.unicodeScalars.allSatisfy { $0.value >= 0x80 }
    }
}

struct TextSearchLiteralCursor {
    private enum Backend {
        case nothing
        case foundation
        case ascii(TextSearchASCIILiteralCursor)
    }

    private let text: NSString
    private let pattern: String
    private let options: NSString.CompareOptions
    private var backend: Backend

    init(
        source: TextSearchSource,
        pattern: String,
        caseSensitive: Bool,
        wholeWord: Bool,
        instrumentation: TextSearchInstrumentation?
    ) {
        text = source.bridged
        self.pattern = pattern
        options = caseSensitive ? [] : [.caseInsensitive]
        let asciiPattern = pattern.utf8.allSatisfy { $0 < 0x80 }
        if asciiPattern,
           source.isASCII || TextSearchASCIIFastPath.supportsMixedText(source.text, caseSensitive: caseSensitive)
        {
            backend = .ascii(
                TextSearchASCIILiteralCursor(
                    asciiSource: source.isASCII ? source.text : nil,
                    storage: source.storage,
                    pattern: pattern,
                    caseSensitive: caseSensitive,
                    wholeWord: wholeWord,
                    instrumentation: instrumentation
                )
            )
        } else if source.isASCII, TextSearchASCIIFastPath.neverMatchesASCII(pattern) {
            backend = .nothing
        } else {
            backend = .foundation
        }
    }

    mutating func next(minimumLocation: Int) -> NSRange? {
        switch backend {
        case .nothing:
            return nil
        case .foundation:
            return nextFoundationMatch(from: minimumLocation)
        case var .ascii(cursor):
            let match = cursor.next(minimumLocation: minimumLocation)
            backend = .ascii(cursor)
            return match
        }
    }

    private func nextFoundationMatch(from location: Int) -> NSRange? {
        let searchRange = NSRange(location: location, length: text.length - location)
        let found = text.range(of: pattern, options: options, range: searchRange)
        return found.location == NSNotFound ? nil : found
    }
}

private struct TextSearchASCIILiteralCursor {
    let asciiSource: String?
    let pattern: [UInt16]
    let prefixTable: [Int]
    let caseSensitive: Bool
    let wholeWord: Bool
    let instrumentation: TextSearchInstrumentation?

    private var units: TextSearchUnitReader
    private var sourceLocation = 0
    private var matchedLength = 0

    init(
        asciiSource: String?,
        storage: NSString,
        pattern: String,
        caseSensitive: Bool,
        wholeWord: Bool,
        instrumentation: TextSearchInstrumentation?
    ) {
        self.asciiSource = asciiSource
        units = TextSearchUnitReader(storage)
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
        self.instrumentation = instrumentation
        let foldedPattern = pattern.utf16.map { Self.fold($0, caseSensitive: caseSensitive) }
        self.pattern = foldedPattern
        prefixTable = Self.makePrefixTable(for: foldedPattern)
    }

    mutating func next(minimumLocation: Int) -> NSRange? {
        guard !pattern.isEmpty else { return nil }

        if let asciiSource, let result = asciiSource.utf8.withContiguousStorageIfAvailable({
            nextASCII(in: $0, minimumLocation: minimumLocation)
        }) {
            return result
        }
        var unitsVisited = 0
        while sourceLocation < units.length {
            let sourceUnit = Self.fold(units.unit(at: sourceLocation), caseSensitive: caseSensitive)
            while matchedLength > 0, sourceUnit != pattern[matchedLength] {
                matchedLength = prefixTable[matchedLength - 1]
            }
            if sourceUnit == pattern[matchedLength] {
                matchedLength += 1
            }
            sourceLocation += 1
            unitsVisited += 1

            guard matchedLength == pattern.count else { continue }
            let match = NSRange(location: sourceLocation - pattern.count, length: pattern.count)
            matchedLength = prefixTable[matchedLength - 1]
            if match.location >= minimumLocation, isEligible(match) {
                instrumentation?.recordLiteralVisit(
                    sourceLength: unitsVisited,
                    keyLength: unitsVisited
                )
                return match
            }
        }

        instrumentation?.recordLiteralVisit(sourceLength: unitsVisited, keyLength: unitsVisited)
        return nil
    }

    private mutating func nextASCII(in bytes: UnsafeBufferPointer<UInt8>, minimumLocation: Int) -> NSRange? {
        let initialLocation = sourceLocation
        defer {
            let visited = sourceLocation - initialLocation
            instrumentation?.recordLiteralVisit(sourceLength: visited, keyLength: visited)
        }
        while sourceLocation < bytes.count {
            let location = plainsong_next_ascii_match(
                bytes.baseAddress, bytes.count, pattern, pattern.count, prefixTable, caseSensitive,
                &sourceLocation, &matchedLength
            )
            guard location >= 0 else { break }
            let match = NSRange(location: location, length: pattern.count)
            guard location >= minimumLocation else { continue }
            if wholeWord {
                if location > 0, Self.isASCIIWord(UInt16(bytes[location - 1])) { continue }
                let end = NSMaxRange(match)
                if end < bytes.count, Self.isASCIIWord(UInt16(bytes[end])) { continue }
            }
            return match
        }
        return nil
    }

    private mutating func isEligible(_ range: NSRange) -> Bool {
        guard wholeWord else { return true }
        let before = range.location - 1
        let after = NSMaxRange(range)
        return (before < 0 || !Self.isASCIIWord(units.unit(at: before)))
            && (after >= units.length || !Self.isASCIIWord(units.unit(at: after)))
    }

    private static func makePrefixTable(for pattern: [UInt16]) -> [Int] {
        guard !pattern.isEmpty else { return [] }
        var table = Array(repeating: 0, count: pattern.count)
        var prefixLength = 0
        for index in 1 ..< pattern.count {
            while prefixLength > 0, pattern[index] != pattern[prefixLength] {
                prefixLength = table[prefixLength - 1]
            }
            if pattern[index] == pattern[prefixLength] {
                prefixLength += 1
                table[index] = prefixLength
            }
        }
        return table
    }

    private static func fold(_ unit: UInt16, caseSensitive: Bool) -> UInt16 {
        guard !caseSensitive, unit >= 65, unit <= 90 else { return unit }
        return unit + 32
    }

    private static func isASCIIWord(_ unit: UInt16) -> Bool {
        (unit >= 48 && unit <= 57)
            || (unit >= 65 && unit <= 90)
            || (unit >= 97 && unit <= 122)
            || unit == 95
    }
}
