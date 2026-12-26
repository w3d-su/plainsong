import CoreFoundation
import Foundation

private struct TextSearchComposedRangeRing {
    private var slots = Array(repeating: NSRange(NSNotFound, 0), count: 8), count = 0, oldest = 0

    func range(containing loc: Int) -> NSRange? {
        (0 ..< count).lazy.map { slots[$0] }.first { loc >= $0.location && loc - $0.location < $0.length }
    }

    mutating func insert(_ range: NSRange) {
        slots[oldest] = range; oldest = (oldest + 1) % slots.count
        if count < slots.count { count += 1 }
    }
}

struct TextSearchComposedSequenceCache {
    let storage: NSString, storageLength: Int, isPureASCII: Bool
    let instrumentation: TextSearchInstrumentation?, utf16Units: [UInt16]?
    private var recentRanges = TextSearchComposedRangeRing(), pinnedOversized = TextSearchComposedRangeRing()
    private var mostRecent: NSRange?, wordSegmentation: TextSearchWordSegmentation?

    init(
        storage: NSString, storageLength: Int? = nil, isPureASCII: Bool = false,
        instrumentation: TextSearchInstrumentation?, utf16Units: [UInt16]? = nil
    ) {
        self.storage = storage; self.storageLength = storageLength ?? storage.length
        self.isPureASCII = isPureASCII; self.instrumentation = instrumentation; self.utf16Units = utf16Units
    }

    @inline(__always)
    func unit(at loc: Int) -> UInt16 {
        utf16Units?[loc] ?? storage.character(at: loc)
    }

    mutating func isWordSegmentationBoundary(_ loc: Int) -> Bool {
        if wordSegmentation == nil { wordSegmentation = TextSearchWordSegmentation(
            storage: storage,
            instrumentation: instrumentation
        ) }
        return wordSegmentation!.isBoundary(loc)
    }

    mutating func range(containing loc: Int) -> NSRange {
        precondition(loc >= 0 && loc < storageLength)
        if let units = utf16Units {
            if let fast = Self.fastComposedRange(containing: loc, in: units) { return fast }
        } else if isPureASCII {
            let unit = storage.character(at: loc)
            if unit == 13, loc + 1 < storageLength, storage.character(at: loc + 1) == 10 { return NSRange(loc, 2) }
            if unit == 10, loc > 0, storage.character(at: loc - 1) == 13 { return NSRange(loc - 1, 2) }
            return NSRange(loc, 1)
        }
        if let recent = mostRecent, loc >= recent.location, loc < NSMaxRange(recent) { return recent }
        if let hit = pinnedOversized.range(containing: loc) ?? recentRanges.range(containing: loc) {
            mostRecent = hit; return hit
        }
        let loaded = storage.rangeOfComposedCharacterSequence(at: loc)
        instrumentation?.recordComposedSequenceLoad(length: loaded.length)
        mostRecent = loaded
        if loaded.length > TextSearchEngine.maximumPreviewContextUTF16PerSide {
            pinnedOversized.insert(loaded)
        } else {
            recentRanges.insert(loaded)
        }
        return loaded
    }

    func isWordCharacter(in range: NSRange) -> Bool {
        utf16Units.map { TextSearchWordBoundary.isWordCharacter(in: range, units: $0) }
            ?? TextSearchWordBoundary.isWordCharacter(in: range, storage: storage)
    }

    func usesWordSegmentation(in range: NSRange) -> Bool {
        utf16Units.map { TextSearchWordBoundary.usesWordSegmentation(in: range, units: $0) }
            ?? TextSearchWordBoundary.usesWordSegmentation(in: range, storage: storage)
    }

    @inline(__always)
    private static func fastComposedRange(containing loc: Int, in units: [UInt16]) -> NSRange? {
        @inline(__always) func isComb(_ ch: UInt16) -> Bool {
            ch >= 0x0300 && ch <= 0x036F
        }
        @inline(__always) func isBase(_ ch: UInt16) -> Bool {
            (ch >= 0x20 && ch <= 0x7E) || (ch >= 0x00A1 && ch <= 0x024F && ch != 0x00AD)
                || (ch >= 0x0370 && ch <= 0x04FF) || (ch >= 0x4E00 && ch <= 0x9FFF) || ch == 0x3001 || ch == 0x3002
        }
        @inline(__always) func isAfter(_ ch: UInt16) -> Bool {
            isBase(ch) || ch == 0x0A || ch == 0x0D || ch == 0x09
        }
        return units.withUnsafeBufferPointer { buf in
            var start = loc
            while start > 0, isComb(buf[start]) {
                start -= 1
            }
            guard isBase(buf[start]),
                  start == 0 || isAfter(buf[start - 1]) || isComb(buf[start - 1]) else { return nil }
            var end = start + 1
            while end < buf.count, isComb(buf[end]) {
                end += 1
            }
            return end == buf.count || isAfter(buf[end]) ? NSRange(start, end - start) : nil
        }
    }
}

enum TextSearchWordBoundary {
    @inline(__always)
    static func isASCIIWord(_ unit: UInt16) -> Bool {
        (unit >= 48 && unit <= 57) || (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == 95
    }

    static func isWholeWordMatch(
        _ range: NSRange, storageLength: Int, composedSequences: inout TextSearchComposedSequenceCache
    ) -> Bool {
        let end = NSMaxRange(range)
        func isBoundary(_ loc: Int) -> Bool {
            loc == 0 || loc == storageLength || composedSequences
                .range(containing: loc).location == loc
        }
        func isWordEdge(at edge: Int, outside: Int, inside: Int) -> Bool {
            guard outside >= 0, outside < storageLength else { return true }
            let outRange = composedSequences.range(containing: outside)
            guard composedSequences.isWordCharacter(in: outRange) else { return true }
            let inRange = composedSequences.range(containing: inside)
            guard composedSequences.usesWordSegmentation(in: outRange) || composedSequences
                .usesWordSegmentation(in: inRange)
            else { return false }
            return composedSequences.isWordSegmentationBoundary(edge)
        }
        guard range.location >= 0, range.length > 0, end <= storageLength,
              isBoundary(range.location), isBoundary(end) else { return false }
        return isWordEdge(at: range.location, outside: range.location - 1, inside: range.location)
            && isWordEdge(at: end, outside: end, inside: end - 1)
    }

    static func usesWordSegmentation(in range: NSRange, storage: NSString) -> Bool {
        anyScalar(in: range, read: { storage.character(at: $0) }, where: usesWordSegmentation)
    }

    static func usesWordSegmentation(in range: NSRange, units: [UInt16]) -> Bool {
        anyScalar(in: range, read: { units[$0] }, where: usesWordSegmentation)
    }

    static func usesWordSegmentation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0 ..< 0x0E00: false
        case 0x0E00 ... 0x0EFF, 0x1000 ... 0x109F, 0x1780 ... 0x17FF, 0x3005 ... 0x3007,
             0x3021 ... 0x3029, 0x3038 ... 0x303C, 0x3040 ... 0x30FF, 0x31F0 ... 0x31FF, 0xFF66 ... 0xFF9F: true
        case 0x0F00 ..< 0x2E80: false
        default: scalar.properties.isIdeographic
        }
    }

    static func isWordCharacter(in range: NSRange, storage: NSString) -> Bool {
        anyScalar(in: range, read: { storage.character(at: $0) }, where: isWordScalar)
    }

    static func isWordCharacter(in range: NSRange, units: [UInt16]) -> Bool {
        anyScalar(in: range, read: { units[$0] }, where: isWordScalar)
    }

    static func isWordCharacter(in character: Character) -> Bool {
        character.unicodeScalars
            .contains(where: isWordScalar)
    }

    static func isWordCharacter(in string: String) -> Bool {
        string.unicodeScalars.contains(where: isWordScalar)
    }

    @inline(__always)
    private static func anyScalar(in range: NSRange, read: (Int) -> UInt16,
                                  where predicate: (Unicode.Scalar) -> Bool) -> Bool
    {
        var loc = range.location, end = NSMaxRange(range)
        while loc < end {
            let unit = read(loc); loc += 1
            if let scalar = Unicode.Scalar(unit) { if predicate(scalar) { return true }; continue }
            guard UTF16.isLeadSurrogate(unit), loc < end else { continue }
            let trail = read(loc)
            guard UTF16.isTrailSurrogate(trail) else { continue }
            loc += 1
            if let scalar = Unicode.Scalar(0x10000 + (UInt32(unit - 0xD800) << 10) + UInt32(trail - 0xDC00)),
               predicate(scalar) { return true }
        }
        return false
    }

    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        let val = scalar.value
        if val < 0x80 { return isASCIIWord(UInt16(val)) }
        if (0x00C0 ... 0x024F).contains(val), val != 0x00D7, val != 0x00F7 { return true }
        if (0x4E00 ... 0x9FFF).contains(val) { return true }
        return switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter,
             .otherLetter, .decimalNumber, .letterNumber, .otherNumber: true
        default: false
        }
    }
}

struct TextSearchWordSegmentation {
    static let windowMargin = 64, windowSpan = 1024

    let storage: NSString, instrumentation: TextSearchInstrumentation?
    private var tokenizer: CFStringTokenizer?, trustedStart = 0, trustedEnd = -1, boundaries: [Int] = []

    init(storage: NSString, instrumentation: TextSearchInstrumentation?) {
        self.storage = storage; self.instrumentation = instrumentation
    }

    mutating func isBoundary(_ loc: Int) -> Bool {
        guard loc > 0, loc < storage.length else { return true }
        if loc < trustedStart || loc > trustedEnd { loadWindow(around: loc) }
        let idx = boundaries.lowerBound { $0 >= loc }
        return idx < boundaries.count && boundaries[idx] == loc
    }

    private mutating func loadWindow(around loc: Int) {
        let len = storage.length
        var start = max(0, loc - 2 * Self.windowMargin)
        if start > 0 { start = storage.rangeOfComposedCharacterSequence(at: start).location }
        var end = min(len, loc + Self.windowSpan)
        if end < len {
            let comp = storage.rangeOfComposedCharacterSequence(at: end)
            end = comp.location > loc ? comp.location : NSMaxRange(comp)
        }
        let window = CFRange(location: start, length: max(0, end - start)), cf = storage as CFString
        if let tokenizer {
            CFStringTokenizerSetString(tokenizer, cf, window)
        } else {
            tokenizer = CFStringTokenizerCreate(
                kCFAllocatorDefault,
                cf,
                window,
                kCFStringTokenizerUnitWordBoundary,
                nil
            )
        }
        instrumentation?.recordWordSegmentationWindow(length: window.length)
        var loaded = [start]
        if let tokenizer {
            while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
                let tok = CFStringTokenizerGetCurrentTokenRange(tokenizer)
                if loaded.last != tok.location { loaded.append(tok.location) }
                loaded.append(tok.location + tok.length)
            }
        }
        if loaded.last != end { loaded.append(end) }
        boundaries = loaded
        trustedStart = min(start == 0 ? 0 : start + Self.windowMargin, loc)
        trustedEnd = max(end == len ? len : end - Self.windowMargin, loc)
    }
}
