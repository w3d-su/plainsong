internal import SourceTextBuffers
import Foundation

struct TextSearchLiteralCursor {
    private enum Backend {
        case ascii(ASCIICursor)
        case utf16KMP(UTF16KMPCursor)
        case foundation
    }

    let isPureASCII: Bool
    let utf16Units: [UInt16]?
    private let storage: NSString
    private let pattern: String
    private let options: NSString.CompareOptions
    private var backend: Backend

    init(
        text: String, storage: NSString, pattern: String,
        caseSensitive: Bool, wholeWord: Bool, instrumentation: TextSearchInstrumentation?
    ) {
        self.storage = storage
        self.pattern = pattern
        options = caseSensitive ? [] : [.caseInsensitive]

        let asciiPattern = pattern.utf8.allSatisfy { $0 < 0x80 }
        let asciiText = text.utf8.withContiguousStorageIfAvailable {
            plainsong_is_ascii($0.baseAddress, $0.count)
        } == true
        isPureASCII = asciiText

        if asciiPattern, asciiText {
            utf16Units = nil
            backend = .ascii(ASCIICursor(
                text: text, pattern: pattern, caseSensitive: caseSensitive,
                wholeWord: wholeWord, instrumentation: instrumentation
            ))
            return
        }

        let length = storage.length
        var units = [UInt16](repeating: 0, count: length)
        storage.getCharacters(&units, range: NSRange(location: 0, length: length))
        utf16Units = units
        backend = Self.selectUTF16Backend(
            UTF16SelectionInput(
                text: text, units: units, pattern: Array(pattern.utf16), asciiPattern: asciiPattern,
                caseSensitive: caseSensitive, wholeWord: wholeWord, instrumentation: instrumentation
            )
        )
    }

    private struct UTF16SelectionInput {
        let text: String
        let units: [UInt16]
        let pattern: [UInt16]
        let asciiPattern: Bool
        let caseSensitive: Bool
        let wholeWord: Bool
        let instrumentation: TextSearchInstrumentation?
    }

    private static func selectUTF16Backend(_ input: UTF16SelectionInput) -> Backend {
        let srcFlags = input.units.withUnsafeBufferPointer { plainsong_classify_utf16($0.baseAddress, $0.count) }
        let patFlags = input.pattern.withUnsafeBufferPointer { plainsong_classify_utf16($0.baseAddress, $0.count) }
        let combined = srcFlags | patFlags

        var useUTF16KMP = false
        var rejectTrailingCombining = false
        var prefilterASCIIWholeWord = false

        if input.asciiPattern, supportsMixedASCII(input.text, caseSensitive: input.caseSensitive) {
            useUTF16KMP = true
            prefilterASCIIWholeWord = input.wholeWord
        } else if input.caseSensitive {
            let formA = (combined & UInt32(PLAINSONG_UTF16_SAFE_NFC_SENSITIVE)) == 0
            let formB = (combined & UInt32(PLAINSONG_UTF16_DECOMPOSABLE_OR_SPECIAL)) == 0
                && (combined & UInt32(PLAINSONG_UTF16_ADJACENT_COMBINING)) == 0
            if formA || formB {
                useUTF16KMP = true
                rejectTrailingCombining = formB && (srcFlags & UInt32(PLAINSONG_UTF16_COMBINING_0300)) != 0
            }
        } else if (combined & UInt32(PLAINSONG_UTF16_SAFE_CJK_INSENSITIVE)) == 0 {
            useUTF16KMP = true
        }

        guard useUTF16KMP else { return .foundation }
        return .utf16KMP(UTF16KMPCursor(
            units: input.units, pattern: input.pattern, asciiFold: !input.caseSensitive,
            rejectTrailingCombining: rejectTrailingCombining,
            prefilterASCIIWholeWord: prefilterASCIIWholeWord,
            instrumentation: input.instrumentation
        ))
    }

    mutating func next(minimumLocation: Int) -> NSRange? {
        switch backend {
        case var .ascii(cursor):
            backend = .foundation
            defer { backend = .ascii(cursor) }
            return cursor.next(minimumLocation: minimumLocation)
        case var .utf16KMP(cursor):
            backend = .foundation
            defer { backend = .utf16KMP(cursor) }
            return cursor.next(minimumLocation: minimumLocation)
        case .foundation:
            let range = NSRange(location: minimumLocation, length: storage.length - minimumLocation)
            let found = storage.range(of: pattern, options: options, range: range)
            return found.location == NSNotFound ? nil : found
        }
    }

    private static func supportsMixedASCII(_ text: String, caseSensitive: Bool) -> Bool {
        text.unicodeScalars.allSatisfy { scalar in
            guard scalar.value >= 0x80 else { return true }
            guard scalar.properties.generalCategory == .otherSymbol,
                  !scalar.properties.isDefaultIgnorableCodePoint
            else { return false }
            let source = String(scalar)
            let folded = caseSensitive
                ? source.decomposedStringWithCanonicalMapping
                : source.folding(options: [.caseInsensitive], locale: nil)
                .decomposedStringWithCompatibilityMapping
            return !folded.isEmpty && folded.unicodeScalars.allSatisfy { $0.value >= 0x80 }
        }
    }
}

private struct ASCIICursor {
    let text: String
    let pattern: [UInt16]
    let prefixTable: [Int]
    let caseSensitive: Bool
    let wholeWord: Bool
    let instrumentation: TextSearchInstrumentation?
    private var sourceLocation = 0
    private var matchedLength = 0

    init(
        text: String, pattern: String, caseSensitive: Bool,
        wholeWord: Bool, instrumentation: TextSearchInstrumentation?
    ) {
        self.text = text
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
        self.instrumentation = instrumentation
        let units = pattern.utf16.map { !caseSensitive && $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 }
        self.pattern = units
        prefixTable = Self.makePrefixTable(for: units)
    }

    mutating func next(minimumLocation: Int) -> NSRange? {
        if minimumLocation >= sourceLocation {
            sourceLocation = minimumLocation
            matchedLength = 0
        }
        return text.utf8.withContiguousStorageIfAvailable { bytes -> NSRange? in
            let initial = sourceLocation
            defer {
                let visited = sourceLocation - initial
                instrumentation?.recordLiteralVisit(sourceLength: visited, keyLength: visited)
            }
            return pattern.withUnsafeBufferPointer { patBuf in
                prefixTable.withUnsafeBufferPointer { prefBuf in
                    while sourceLocation < bytes.count {
                        let loc = plainsong_next_ascii_match(
                            bytes.baseAddress, bytes.count, patBuf.baseAddress, patBuf.count, prefBuf.baseAddress,
                            caseSensitive, &sourceLocation, &matchedLength
                        )
                        guard loc >= 0 else { break }
                        guard loc >= minimumLocation else { continue }
                        if wholeWord {
                            if loc > 0, Self.isASCIIWord(bytes[loc - 1]) { continue }
                            let end = loc + patBuf.count
                            if end < bytes.count, Self.isASCIIWord(bytes[end]) { continue }
                        }
                        return NSRange(location: loc, length: patBuf.count)
                    }
                    return nil
                }
            }
        } ?? nil
    }

    private static func isASCIIWord(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || byte == 95
    }

    static func makePrefixTable(for pattern: [UInt16]) -> [Int] {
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
}

private struct UTF16KMPCursor {
    let units: [UInt16]
    let pattern: [UInt16]
    let prefixTable: [Int]
    let asciiFold: Bool
    let rejectTrailingCombining: Bool
    let prefilterASCIIWholeWord: Bool
    let instrumentation: TextSearchInstrumentation?
    private var sourceLocation = 0
    private var matchedLength = 0

    init(
        units: [UInt16], pattern: [UInt16], asciiFold: Bool,
        rejectTrailingCombining: Bool, prefilterASCIIWholeWord: Bool,
        instrumentation: TextSearchInstrumentation?
    ) {
        self.units = units
        self.asciiFold = asciiFold
        self.rejectTrailingCombining = rejectTrailingCombining
        self.prefilterASCIIWholeWord = prefilterASCIIWholeWord
        self.instrumentation = instrumentation
        let folded = asciiFold ? pattern.map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 } : pattern
        self.pattern = folded
        prefixTable = ASCIICursor.makePrefixTable(for: folded)
    }

    mutating func next(minimumLocation: Int) -> NSRange? {
        if minimumLocation >= sourceLocation {
            sourceLocation = minimumLocation
            matchedLength = 0
        }
        let initial = sourceLocation
        defer {
            let visited = sourceLocation - initial
            instrumentation?.recordLiteralVisit(sourceLength: visited, keyLength: visited)
        }
        return units.withUnsafeBufferPointer { buf -> NSRange? in
            pattern.withUnsafeBufferPointer { patBuf in
                prefixTable.withUnsafeBufferPointer { prefBuf in
                    while sourceLocation < buf.count {
                        let loc = plainsong_next_utf16_kmp(
                            buf.baseAddress, buf.count, patBuf.baseAddress, patBuf.count, prefBuf.baseAddress,
                            asciiFold, rejectTrailingCombining, &sourceLocation, &matchedLength
                        )
                        guard loc >= 0 else { break }
                        guard loc >= minimumLocation else { continue }
                        if prefilterASCIIWholeWord {
                            if loc > 0, Self.isASCIIWord(buf[loc - 1]) { continue }
                            let end = loc + patBuf.count
                            if end < buf.count, Self.isASCIIWord(buf[end]) { continue }
                        }
                        return NSRange(location: loc, length: patBuf.count)
                    }
                    return nil
                }
            }
        }
    }

    private static func isASCIIWord(_ unit: UInt16) -> Bool {
        (unit >= 48 && unit <= 57) || (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == 95
    }
}
