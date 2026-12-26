import Darwin
import Foundation
import MarkdownCore

/// Fast raw UTF-8 validator and needle pre-filter avoiding `String` / `NSString` decoding on non-matching files.
struct RawUTF8Prefilter: Sendable {
    struct UTF8Scan: Sendable {
        let isValid: Bool
        let hasSpecialFoldToASCII: Bool
    }

    private enum Mode: Sendable {
        case exactASCIIBytes([UInt8])
        case asciiCaseInsensitive([UInt8])
        case mustDecode
    }

    private let mode: Mode

    init(query: TextSearchQuery) {
        let utf8 = Array(query.pattern.utf8)
        guard !utf8.isEmpty, !utf8.contains(where: { $0 >= 0x80 }) else {
            mode = .mustDecode
            return
        }
        let isCaseSensitive: Bool = switch query.caseSensitivity {
        case .sensitive: true
        case .insensitive: false
        case .smart: utf8.contains { $0 >= 0x41 && $0 <= 0x5A }
        }
        mode = isCaseSensitive
            ? .exactASCIIBytes(utf8)
            : .asciiCaseInsensitive(utf8.map { ($0 >= 0x41 && $0 <= 0x5A) ? ($0 | 0x20) : $0 })
    }

    func mightMatch(_ data: Data, hasSpecialFoldToASCII: Bool) -> Bool {
        switch mode {
        case .mustDecode:
            return true
        case let .exactASCIIBytes(needle):
            return containsExactBytes(needle, in: data)
        case let .asciiCaseInsensitive(lowerNeedle):
            guard !hasSpecialFoldToASCII else { return true }
            return containsASCIICaseInsensitive(lowerNeedle, in: data)
        }
    }

    private func containsExactBytes(_ needle: [UInt8], in data: Data) -> Bool {
        guard data.count >= needle.count else { return false }
        return data.withUnsafeBytes { haystack in
            needle.withUnsafeBytes { target in
                guard let hayBase = haystack.baseAddress, let targetBase = target.baseAddress else { return false }
                return Darwin.memmem(hayBase, haystack.count, targetBase, target.count) != nil
            }
        }
    }

    private func containsASCIICaseInsensitive(_ lowerNeedle: [UInt8], in data: Data) -> Bool {
        let needleCount = lowerNeedle.count
        guard data.count >= needleCount else { return false }
        let firstLower = lowerNeedle[0]
        let firstUpper = (firstLower >= 0x61 && firstLower <= 0x7A) ? (firstLower & ~0x20) : firstLower
        return data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let limit = bytes.count - needleCount
            for idx in 0 ... limit where bytes[idx] == firstLower || bytes[idx] == firstUpper {
                if matchesRemainingCaseInsensitive(bytes, at: idx, lowerNeedle: lowerNeedle) {
                    return true
                }
            }
            return false
        }
    }

    private func matchesRemainingCaseInsensitive(
        _ bytes: UnsafeBufferPointer<UInt8>,
        at start: Int,
        lowerNeedle: [UInt8]
    ) -> Bool {
        for offset in 1 ..< lowerNeedle.count {
            var ch = bytes[start + offset]
            if ch >= 0x41, ch <= 0x5A { ch |= 0x20 }
            if ch != lowerNeedle[offset] { return false }
        }
        return true
    }

    /// Validates RFC 3629 UTF-8 with an 8-byte ASCII fast path and detects ASCII-folding Unicode scalars.
    static func scanUTF8(_ data: Data) -> UTF8Scan {
        data.withUnsafeBytes { raw in
            let count = raw.count
            guard count > 0, let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return UTF8Scan(isValid: true, hasSpecialFoldToASCII: false)
            }
            var hasSpecial = false
            var index = 0
            while index < count {
                index = advanceASCIIWords(raw, from: index, count: count)
                guard index < count else { break }
                guard let step = consumeUTF8Scalar(base, at: index, count: count) else {
                    return UTF8Scan(isValid: false, hasSpecialFoldToASCII: false)
                }
                if step.specialFold { hasSpecial = true }
                index += step.length
            }
            return UTF8Scan(isValid: true, hasSpecialFoldToASCII: hasSpecial)
        }
    }

    private static func advanceASCIIWords(_ raw: UnsafeRawBufferPointer, from start: Int, count: Int) -> Int {
        var index = start
        while index + 8 <= count {
            let word = raw.loadUnaligned(fromByteOffset: index, as: UInt64.self)
            if (word & 0x8080_8080_8080_8080) != 0 { break }
            index += 8
        }
        return index
    }

    private static func consumeUTF8Scalar(
        _ base: UnsafePointer<UInt8>,
        at index: Int,
        count: Int
    ) -> (length: Int, specialFold: Bool)? {
        let lead = base[index]
        if lead < 0x80 { return (1, false) }
        if (0xC2 ... 0xDF).contains(lead) {
            return consumeTwoByteScalar(base, lead: lead, at: index, count: count)
        }
        if (0xE0 ... 0xEF).contains(lead) {
            return consumeThreeByteScalar(base, lead: lead, at: index, count: count)
        }
        if (0xF0 ... 0xF4).contains(lead) {
            return consumeFourByteScalar(base, lead: lead, at: index, count: count)
        }
        return nil
    }

    private static func consumeTwoByteScalar(
        _ base: UnsafePointer<UInt8>,
        lead: UInt8,
        at index: Int,
        count: Int
    ) -> (length: Int, specialFold: Bool)? {
        guard index + 1 < count, (base[index + 1] & 0xC0) == 0x80 else { return nil }
        let next = base[index + 1]
        let special = (lead == 0xC3 && next == 0x9F)
            || (lead == 0xC4 && (next == 0xB0 || next == 0xB1))
            || (lead == 0xC5 && next == 0xBF)
        return (2, special)
    }

    private static func consumeThreeByteScalar(
        _ base: UnsafePointer<UInt8>,
        lead: UInt8,
        at index: Int,
        count: Int
    ) -> (length: Int, specialFold: Bool)? {
        guard index + 2 < count else { return nil }
        let byte1 = base[index + 1]
        let byte2 = base[index + 2]
        guard (byte1 & 0xC0) == 0x80, (byte2 & 0xC0) == 0x80 else { return nil }
        if (lead == 0xE0 && byte1 < 0xA0) || (lead == 0xED && byte1 >= 0xA0) { return nil }
        let special = (lead == 0xE2 && byte1 == 0x84 && byte2 == 0xAA)
            || (lead == 0xE1 && byte1 == 0xBA && byte2 == 0x9E)
        return (3, special)
    }

    private static func consumeFourByteScalar(
        _ base: UnsafePointer<UInt8>,
        lead: UInt8,
        at index: Int,
        count: Int
    ) -> (length: Int, specialFold: Bool)? {
        guard index + 3 < count else { return nil }
        let byte1 = base[index + 1]
        let byte2 = base[index + 2]
        let byte3 = base[index + 3]
        guard (byte1 & 0xC0) == 0x80, (byte2 & 0xC0) == 0x80, (byte3 & 0xC0) == 0x80 else { return nil }
        if (lead == 0xF0 && byte1 < 0x90) || (lead == 0xF4 && byte1 >= 0x90) { return nil }
        return (4, false)
    }
}
