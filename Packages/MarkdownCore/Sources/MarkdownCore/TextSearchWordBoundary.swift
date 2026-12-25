import CoreFoundation
import Foundation

private struct TextSearchComposedRangeRing {
    private var slots: [NSRange]
    private var count = 0
    private var oldest = 0

    init(capacity: Int) {
        slots = Array(repeating: NSRange(location: NSNotFound, length: 0), count: capacity)
    }

    func range(containing location: Int) -> NSRange? {
        for index in 0 ..< count {
            let candidate = slots[index]
            if location >= candidate.location, location - candidate.location < candidate.length {
                return candidate
            }
        }
        return nil
    }

    mutating func insert(_ range: NSRange) {
        slots[oldest] = range
        oldest = (oldest + 1) % slots.count
        if count < slots.count { count += 1 }
    }
}

struct TextSearchComposedSequenceCache {
    private static let capacity = 8

    let storage: NSString
    let storageLength: Int
    let isPureASCII: Bool
    let instrumentation: TextSearchInstrumentation?
    let utf16Units: [UInt16]?
    private var recentRanges = TextSearchComposedRangeRing(capacity: capacity)
    private var pinnedOversizedRanges = TextSearchComposedRangeRing(capacity: capacity)
    private var mostRecentRange: NSRange?
    private var wordSegmentation: TextSearchWordSegmentation?

    init(
        storage: NSString,
        storageLength: Int? = nil,
        isPureASCII: Bool = false,
        instrumentation: TextSearchInstrumentation?,
        utf16Units: [UInt16]? = nil
    ) {
        self.storage = storage
        self.storageLength = storageLength ?? storage.length
        self.isPureASCII = isPureASCII
        self.instrumentation = instrumentation
        self.utf16Units = utf16Units
    }

    @inline(__always)
    func unit(at location: Int) -> UInt16 {
        if let utf16Units { return utf16Units[location] }
        return storage.character(at: location)
    }

    mutating func isWordSegmentationBoundary(_ location: Int) -> Bool {
        if wordSegmentation == nil {
            wordSegmentation = TextSearchWordSegmentation(storage: storage, instrumentation: instrumentation)
        }
        return wordSegmentation!.isBoundary(location)
    }

    mutating func range(containing location: Int) -> NSRange {
        precondition(location >= 0 && location < storageLength)
        if let units = utf16Units {
            if let fast = Self.fastComposedRange(containing: location, in: units) { return fast }
        } else if isPureASCII {
            // In pure-ASCII text, every UTF-16 unit is its own grapheme cluster except `\r\n`.
            let unit = storage.character(at: location)
            if unit == 13, location + 1 < storageLength, storage.character(at: location + 1) == 10 {
                return NSRange(location: location, length: 2)
            }
            if unit == 10, location > 0, storage.character(at: location - 1) == 13 {
                return NSRange(location: location - 1, length: 2)
            }
            return NSRange(location: location, length: 1)
        }
        if let mostRecent = mostRecentRange,
           location >= mostRecent.location, location < mostRecent.location + mostRecent.length
        {
            return mostRecent
        }
        if let pinned = pinnedOversizedRanges.range(containing: location) {
            mostRecentRange = pinned
            return pinned
        }
        if let cached = recentRanges.range(containing: location) {
            mostRecentRange = cached
            return cached
        }
        let loaded = storage.rangeOfComposedCharacterSequence(at: location)
        instrumentation?.recordComposedSequenceLoad(length: loaded.length)
        mostRecentRange = loaded
        if loaded.length > TextSearchEngine.maximumPreviewContextUTF16PerSide {
            pinnedOversizedRanges.insert(loaded)
        } else {
            recentRanges.insert(loaded)
        }
        return loaded
    }

    func isWordCharacter(in range: NSRange) -> Bool {
        if let utf16Units {
            return TextSearchWordBoundary.isWordCharacter(in: range, units: utf16Units)
        }
        return TextSearchWordBoundary.isWordCharacter(in: range, storage: storage)
    }

    func usesWordSegmentation(in range: NSRange) -> Bool {
        if let utf16Units {
            return TextSearchWordBoundary.usesWordSegmentation(in: range, units: utf16Units)
        }
        return TextSearchWordBoundary.usesWordSegmentation(in: range, storage: storage)
    }

    /// Zero-ObjC fast path for UAX #29 extended grapheme clusters composed solely of simple
    /// non-joining BMP bases (`0x20...0x7E`, Latin `0xA1...0x24F` excl. `0xAD`, Greek/Cyrillic,
    /// CJK `0x4E00...0x9FFF`) with optional U+0300..U+036F combining marks.
    @inline(__always)
    private static func fastComposedRange(containing location: Int, in units: [UInt16]) -> NSRange? {
        units.withUnsafeBufferPointer { buf in
            let count = buf.count
            var start = location
            while start > 0, isSimpleCombiningMark(buf[start]) {
                start -= 1
            }
            guard isSimpleBase(buf[start]) else { return nil }
            if start > 0, !isSimpleBoundaryBefore(buf[start - 1]) { return nil }
            var end = start + 1
            while end < count, isSimpleCombiningMark(buf[end]) {
                end += 1
            }
            if end < count, !isSimpleBoundaryAfter(buf[end]) { return nil }
            return NSRange(location: start, length: end - start)
        }
    }

    @inline(__always)
    private static func isSimpleCombiningMark(_ unit: UInt16) -> Bool {
        unit >= 0x0300 && unit <= 0x036F
    }

    @inline(__always)
    private static func isSimpleBase(_ unit: UInt16) -> Bool {
        (unit >= 0x20 && unit <= 0x7E)
            || (unit >= 0x00A1 && unit <= 0x024F && unit != 0x00AD)
            || (unit >= 0x0370 && unit <= 0x04FF)
            || (unit >= 0x4E00 && unit <= 0x9FFF)
            || unit == 0x3001 || unit == 0x3002
    }

    @inline(__always)
    private static func isSimpleBoundaryBefore(_ unit: UInt16) -> Bool {
        isSimpleBase(unit) || isSimpleCombiningMark(unit) || unit == 0x0A || unit == 0x0D || unit == 0x09
    }

    @inline(__always)
    private static func isSimpleBoundaryAfter(_ unit: UInt16) -> Bool {
        isSimpleBase(unit) || unit == 0x0A || unit == 0x0D || unit == 0x09
    }
}

enum TextSearchWordBoundary {
    static func isWholeWordMatch(
        _ range: NSRange,
        storageLength: Int,
        composedSequences: inout TextSearchComposedSequenceCache
    ) -> Bool {
        let matchEnd = range.location + range.length
        guard range.location >= 0, range.length > 0, matchEnd <= storageLength,
              isBoundary(range.location, length: storageLength, cache: &composedSequences),
              isBoundary(matchEnd, length: storageLength, cache: &composedSequences)
        else { return false }
        return isWordEdge(at: range.location, outside: range.location - 1, inside: range.location,
                          length: storageLength, cache: &composedSequences)
            && isWordEdge(at: matchEnd, outside: matchEnd, inside: matchEnd - 1,
                          length: storageLength, cache: &composedSequences)
    }

    private static func isWordEdge(
        at edge: Int, outside: Int, inside: Int, length: Int,
        cache: inout TextSearchComposedSequenceCache
    ) -> Bool {
        guard outside >= 0, outside < length else { return true }
        let outsideRange = cache.range(containing: outside)
        guard cache.isWordCharacter(in: outsideRange) else { return true }
        let insideRange = cache.range(containing: inside)
        guard cache.usesWordSegmentation(in: outsideRange) || cache.usesWordSegmentation(in: insideRange) else {
            return false
        }
        return cache.isWordSegmentationBoundary(edge)
    }

    private static func isBoundary(
        _ location: Int, length: Int, cache: inout TextSearchComposedSequenceCache
    ) -> Bool {
        location == 0 || location == length || cache.range(containing: location).location == location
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
        case 0x0E00 ... 0x0EFF, 0x1000 ... 0x109F, 0x1780 ... 0x17FF,
             0x3005 ... 0x3007, 0x3021 ... 0x3029, 0x3038 ... 0x303C,
             0x3040 ... 0x30FF, 0x31F0 ... 0x31FF, 0xFF66 ... 0xFF9F: true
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
        character.unicodeScalars.contains(where: isWordScalar)
    }

    static func isWordCharacter(in string: String) -> Bool {
        string.unicodeScalars.contains(where: isWordScalar)
    }

    @inline(__always)
    private static func anyScalar(
        in range: NSRange,
        read: (Int) -> UInt16,
        where predicate: (Unicode.Scalar) -> Bool
    ) -> Bool {
        var location = range.location
        let end = NSMaxRange(range)
        while location < end {
            let unit = read(location)
            location += 1
            if let scalar = Unicode.Scalar(unit) {
                if predicate(scalar) { return true }
                continue
            }
            guard UTF16.isLeadSurrogate(unit), location < end else { continue }
            let trail = read(location)
            guard UTF16.isTrailSurrogate(trail) else { continue }
            location += 1
            let value = 0x10000 + (UInt32(unit - 0xD800) << 10) + UInt32(trail - 0xDC00)
            if let scalar = Unicode.Scalar(value), predicate(scalar) { return true }
        }
        return false
    }

    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        if value == 0x5F { return true }
        if value < 0x80 {
            return (value >= 0x30 && value <= 0x39)
                || (value >= 0x41 && value <= 0x5A)
                || (value >= 0x61 && value <= 0x7A)
        }
        if value >= 0x00C0, value <= 0x00FF, value != 0x00D7, value != 0x00F7 { return true }
        if value >= 0x0100, value <= 0x024F { return true }
        if value >= 0x4E00, value <= 0x9FFF { return true }
        return switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter,
             .otherLetter, .decimalNumber, .letterNumber, .otherNumber: true
        default: false
        }
    }
}

struct TextSearchWordSegmentation {
    static let windowMargin = 64
    static let windowSpan = 1024

    let storage: NSString
    let instrumentation: TextSearchInstrumentation?
    private var tokenizer: CFStringTokenizer?
    private var trustedStart = 0
    private var trustedEnd = -1
    private var boundaries: [Int] = []

    init(storage: NSString, instrumentation: TextSearchInstrumentation?) {
        self.storage = storage
        self.instrumentation = instrumentation
    }

    mutating func isBoundary(_ location: Int) -> Bool {
        guard location > 0, location < storage.length else { return true }
        if location < trustedStart || location > trustedEnd { loadWindow(around: location) }
        var low = 0
        var high = boundaries.count
        while low < high {
            let mid = (low + high) / 2
            if boundaries[mid] < location { low = mid + 1 } else { high = mid }
        }
        return low < boundaries.count && boundaries[low] == location
    }

    private mutating func loadWindow(around location: Int) {
        let length = storage.length
        var start = max(0, location - 2 * Self.windowMargin)
        if start > 0 { start = storage.rangeOfComposedCharacterSequence(at: start).location }
        var end = min(length, location + Self.windowSpan)
        if end < length {
            let composed = storage.rangeOfComposedCharacterSequence(at: end)
            end = composed.location > location ? composed.location : NSMaxRange(composed)
        }
        let window = CFRange(location: start, length: max(0, end - start))
        let string = storage as CFString
        if let tokenizer {
            CFStringTokenizerSetString(tokenizer, string, window)
        } else {
            tokenizer = CFStringTokenizerCreate(
                kCFAllocatorDefault, string, window, kCFStringTokenizerUnitWordBoundary, nil
            )
        }
        instrumentation?.recordWordSegmentationWindow(length: window.length)

        var loaded: [Int] = [start]
        if let tokenizer {
            while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
                let token = CFStringTokenizerGetCurrentTokenRange(tokenizer)
                if loaded.last != token.location { loaded.append(token.location) }
                loaded.append(token.location + token.length)
            }
        }
        if loaded.last != end { loaded.append(end) }
        boundaries = loaded
        trustedStart = min(start == 0 ? 0 : start + Self.windowMargin, location)
        trustedEnd = max(end == length ? length : end - Self.windowMargin, location)
    }
}
