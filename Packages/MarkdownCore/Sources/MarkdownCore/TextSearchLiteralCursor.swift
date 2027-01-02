internal import SourceTextBuffers
import Foundation

struct TextSearchLiteralCursor {
    private enum Backend { case kmp(KMPCursor), foundation }

    let isPureASCII: Bool, utf16Units: [UInt16]?
    private let storage: NSString, pattern: String, options: NSString.CompareOptions
    private var backend: Backend

    init(
        text: String, storage: NSString, pattern: String,
        caseSensitive: Bool, wholeWord: Bool, instrumentation: TextSearchInstrumentation?
    ) {
        self.storage = storage
        self.pattern = pattern
        options = caseSensitive ? [] : [.caseInsensitive]
        let asciiPattern = pattern.utf8.allSatisfy { $0 < 0x80 }
        isPureASCII = text.utf8.withContiguousStorageIfAvailable {
            plainsong_is_ascii($0.baseAddress, $0.count)
        } == true
        if asciiPattern, isPureASCII {
            utf16Units = nil
            backend = .kmp(KMPCursor(
                storage: .ascii(text), pattern: Array(pattern.utf16), asciiFold: !caseSensitive,
                rejectTrailingCombining: false, prefilterASCIIWholeWord: wholeWord, instrumentation: instrumentation
            ))
            return
        }
        let len = storage.length
        var units = [UInt16](repeating: 0, count: len)
        storage.getCharacters(&units, range: NSRange(0, len))
        utf16Units = units
        let patUnits = Array(pattern.utf16)
        let srcFlags = units.withUnsafeBufferPointer { plainsong_classify_utf16($0.baseAddress, $0.count) }
        let combined = srcFlags | patUnits
            .withUnsafeBufferPointer { plainsong_classify_utf16($0.baseAddress, $0.count) }
        var useKMP = false, rejectCombining = false, prefilterWord = false
        if asciiPattern, Self.supportsMixedASCII(text, caseSensitive: caseSensitive) {
            useKMP = true
            prefilterWord = wholeWord
        } else if caseSensitive {
            let formA = (combined & UInt32(PLAINSONG_UTF16_SAFE_NFC_SENSITIVE)) == 0
            let formB = (combined & UInt32(PLAINSONG_UTF16_DECOMPOSABLE_OR_SPECIAL)) == 0
                && (combined & UInt32(PLAINSONG_UTF16_ADJACENT_COMBINING)) == 0
            if formA || formB {
                rejectCombining = formB && (srcFlags & UInt32(PLAINSONG_UTF16_COMBINING_0300)) != 0
                // Foundation finds a letter only without a following accent, but a digit with one too.
                useKMP = !(rejectCombining && pattern.utf8.contains { $0 >= 0x30 && $0 <= 0x39 })
            }
        } else if (combined & UInt32(PLAINSONG_UTF16_SAFE_CJK_INSENSITIVE)) == 0 { useKMP = true }
        backend = useKMP ? .kmp(KMPCursor(
            storage: .utf16(units), pattern: patUnits, asciiFold: !caseSensitive,
            rejectTrailingCombining: rejectCombining, prefilterASCIIWholeWord: prefilterWord,
            instrumentation: instrumentation
        )) : .foundation
    }

    mutating func next(minimumLocation: Int) -> NSRange? {
        switch backend {
        case var .kmp(cursor):
            backend = .foundation
            defer { backend = .kmp(cursor) }
            return cursor.next(minimumLocation: minimumLocation)
        case .foundation:
            let found = storage.range(
                of: pattern,
                options: options,
                range: NSRange(minimumLocation, storage.length - minimumLocation)
            )
            return found.location == NSNotFound ? nil : found
        }
    }

    private static func supportsMixedASCII(_ text: String, caseSensitive: Bool) -> Bool {
        text.unicodeScalars.allSatisfy { scalar in
            guard scalar.value >= 0x80 else { return true }
            guard scalar.properties.generalCategory == .otherSymbol,
                  !scalar.properties.isDefaultIgnorableCodePoint else { return false }
            let src = String(scalar)
            let folded = caseSensitive
                ? src.decomposedStringWithCanonicalMapping
                : src.folding(options: [.caseInsensitive], locale: nil).decomposedStringWithCompatibilityMapping
            return !folded.isEmpty && folded.unicodeScalars.allSatisfy { $0.value >= 0x80 }
        }
    }
}

private struct KMPCursor {
    enum Source { case ascii(String), utf16([UInt16]) }

    let storage: Source, pattern: [UInt16], prefixTable: [Int]
    let asciiFold: Bool, rejectTrailingCombining: Bool, prefilterASCIIWholeWord: Bool
    let instrumentation: TextSearchInstrumentation?
    private var sourceLocation = 0, matchedLength = 0

    init(
        storage: Source, pattern: [UInt16], asciiFold: Bool,
        rejectTrailingCombining: Bool, prefilterASCIIWholeWord: Bool, instrumentation: TextSearchInstrumentation?
    ) {
        self.storage = storage
        self.asciiFold = asciiFold
        self.rejectTrailingCombining = rejectTrailingCombining
        self.prefilterASCIIWholeWord = prefilterASCIIWholeWord
        self.instrumentation = instrumentation
        let folded = asciiFold ? pattern.map(\.asciiLowercased) : pattern
        self.pattern = folded
        var table = Array(repeating: 0, count: folded.count), pref = 0
        for idx in 1 ..< folded.count {
            while pref > 0, folded[idx] != folded[pref] {
                pref = table[pref - 1]
            }
            if folded[idx] == folded[pref] {
                pref += 1
                table[idx] = pref
            }
        }
        prefixTable = table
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
        return pattern.withUnsafeBufferPointer { pat in
            prefixTable.withUnsafeBufferPointer { pref in
                switch storage {
                case let .ascii(text):
                    text.utf8.withContiguousStorageIfAvailable { bytes in
                        scan(
                            count: bytes.count, patLen: pat.count, minLoc: minimumLocation,
                            unitAt: { UInt16(bytes[$0]) },
                            nextMatch: {
                                plainsong_next_ascii_match(
                                    bytes.baseAddress, bytes.count, pat.baseAddress, pat.count,
                                    pref.baseAddress, !asciiFold, &sourceLocation, &matchedLength
                                )
                            }
                        )
                    } ?? nil
                case let .utf16(units):
                    units.withUnsafeBufferPointer { buf in
                        scan(
                            count: buf.count, patLen: pat.count, minLoc: minimumLocation,
                            unitAt: { buf[$0] },
                            nextMatch: {
                                plainsong_next_utf16_kmp(
                                    buf.baseAddress, buf.count, pat.baseAddress, pat.count,
                                    pref.baseAddress, asciiFold, rejectTrailingCombining,
                                    &sourceLocation, &matchedLength
                                )
                            }
                        )
                    }
                }
            }
        }
    }

    private func scan(count: Int, patLen: Int, minLoc: Int, unitAt: (Int) -> UInt16, nextMatch: () -> Int) -> NSRange? {
        while sourceLocation < count {
            let loc = nextMatch()
            guard loc >= 0 else { return nil }
            guard loc >= minLoc else { continue }
            if prefilterASCIIWholeWord {
                if loc > 0, TextSearchWordBoundary.isASCIIWord(unitAt(loc - 1)) { continue }
                if loc + patLen < count, TextSearchWordBoundary.isASCIIWord(unitAt(loc + patLen)) { continue }
            }
            return NSRange(loc, patLen)
        }
        return nil
    }
}
