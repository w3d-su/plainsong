internal import SourceTextBuffers
import Foundation

/// Literal source-text equality, hybrid SIMD native copying, and three-way UTF-16 reconciliation.
public enum ExactSourceText {
    public static func matches(storage: NSString, source: String) -> Bool {
        let cand = source as NSString, len = storage.length
        guard len == cand.length else { return false }
        guard len >= 4096 else { return storage.compare(source, options: .literal) == .orderedSame }
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 8192) { buf in
            let left = buf.baseAddress!, right = left + 4096
            var off = 0
            while off < len {
                let cnt = min(len - off, 4096), rng = NSRange(off, cnt)
                storage.getCharacters(left, range: rng)
                cand.getCharacters(right, range: rng)
                if memcmp(left, right, cnt * MemoryLayout<UInt16>.size) != 0 { return false }
                off += cnt
            }
            return true
        }
    }

    public static func matches(_ lhs: String, _ rhs: String) -> Bool {
        nativeUTF8Matches(lhs, rhs) ?? ((lhs as NSString).compare(rhs, options: .literal) == .orderedSame)
    }

    /// Native strings are valid Unicode, so exact UTF-16 equality is exact UTF-8 byte
    /// equality. `nil` when either side is a bridged (foreign) string.
    public static func nativeUTF8Matches(_ lhs: String, _ rhs: String) -> Bool? {
        lhs.utf8.withContiguousStorageIfAvailable { lBuf in
            rhs.utf8.withContiguousStorageIfAvailable { rBuf in
                lBuf.count == rBuf.count
                    && (lBuf.isEmpty || memcmp(lBuf.baseAddress!, rBuf.baseAddress!, lBuf.count) == 0)
            }
        } ?? nil
    }

    /// Hybrid SIMD ASCII + inline UTF-8 copy of `text`. Returns `nil` on unpaired surrogate.
    public static func nativeCopy(of text: NSString) -> String? {
        let len = text.length
        guard len > 0 else { return "" }
        let chunk = min(len, 8192)
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: chunk) { units in
            if len <= 4096 {
                text.getCharacters(units.baseAddress!, range: NSRange(0, len))
                var valid = true
                let out = String(unsafeUninitializedCapacity: len * 3) { dst in
                    let written = plainsong_utf16_to_utf8(units.baseAddress!, len, dst.baseAddress!)
                    valid = written >= 0
                    return valid ? written : 0
                }
                return valid ? out : nil
            }
            var copied = 0
            var result = String(unsafeUninitializedCapacity: len) { dst in
                while copied < len {
                    let cnt = min(len - copied, chunk)
                    text.getCharacters(units.baseAddress!, range: NSRange(copied, cnt))
                    let ascii = plainsong_copy_ascii(units.baseAddress!, dst.baseAddress! + copied, cnt)
                    copied += ascii
                    if ascii < cnt { break }
                }
                return copied
            }
            if copied == len { return result }
            var bytes: [UInt8] = []
            bytes.reserveCapacity(len - copied + min((len - copied) / 4, 65536))
            let ok = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: units.count * 3) { encoded -> Bool in
                var off = copied
                while off < len {
                    var cnt = min(len - off, units.count)
                    text.getCharacters(units.baseAddress!, range: NSRange(off, cnt))
                    if off + cnt < len, UTF16.isLeadSurrogate(units[cnt - 1]) { cnt -= 1 }
                    let written = plainsong_utf16_to_utf8(units.baseAddress!, cnt, encoded.baseAddress!)
                    guard written >= 0 else { return false }
                    bytes.append(contentsOf: UnsafeBufferPointer(start: encoded.baseAddress!, count: written))
                    off += cnt
                }
                // swiftlint:disable:next optional_data_string_conversion - Foundation drops a leading U+FEFF.
                result.append(String(decoding: bytes, as: UTF8.self))
                return true
            }
            return ok ? result : nil
        }
    }

    public static func reconciling(base: String, current: String, proposed: String) -> String? {
        if matches(current, base) { return proposed }
        if matches(proposed, base) || matches(current, proposed) { return current }
        let baseU = Array(base.utf16), curU = Array(current.utf16), propU = Array(proposed.utf16)
        guard let curRaw = sourceEdits(from: baseU, to: curU),
              let propRaw = sourceEdits(from: baseU, to: propU) else { return nil }
        // A unit diff can change one half of a surrogate pair, so each edit is widened to the whole pair
        // and then conflicts like any overlap instead of merging into a scalar neither side wrote.
        let ordered = (curRaw + propRaw).map { widenSurrogates($0, in: baseU) }.sorted {
            ($0.range.lowerBound, $0.range.upperBound) < ($1.range.lowerBound, $1.range.upperBound)
        }
        var out: [UInt16] = [], previous: SourceEdit?, cursor = 0
        for edit in ordered where edit != previous {
            if edit.range.lowerBound < cursor || edit.range.isEmpty && edit.range == previous?.range { return nil }
            out += baseU[cursor ..< edit.range.lowerBound] + edit.replacement
            cursor = edit.range.upperBound
            previous = edit
        }
        return String(decoding: out + baseU[cursor...], as: UTF16.self)
    }

    private struct SourceEdit: Equatable {
        let range: Range<Int>
        let replacement: [UInt16]
    }

    private static func widenSurrogates(_ edit: SourceEdit, in base: [UInt16]) -> SourceEdit {
        func splits(_ at: Int) -> Bool {
            at > 0 && at < base.count && UTF16.isLeadSurrogate(base[at - 1]) && UTF16.isTrailSurrogate(base[at])
        }
        var low = edit.range.lowerBound, high = edit.range.upperBound, rep = edit.replacement
        if splits(low) {
            low -= 1
            rep.insert(base[low], at: 0)
        }
        if splits(high) {
            rep.append(base[high])
            high += 1
        }
        return SourceEdit(range: low ..< high, replacement: rep)
    }

    private static func sourceEdits(from base: [UInt16], to target: [UInt16]) -> [SourceEdit]? {
        let shorter = min(base.count, target.count)
        var prefix = 0, suffix = 0
        while prefix < shorter, base[prefix] == target[prefix] {
            prefix += 1
        }
        while suffix < shorter - prefix, base[base.count - suffix - 1] == target[target.count - suffix - 1] {
            suffix += 1
        }
        let removed = base[prefix ..< base.count - suffix], inserted = target[prefix ..< target.count - suffix]
        let (smaller, larger) = removed.count <= inserted.count ? (removed, inserted) : (inserted, removed)
        // After trimming, a nonempty gap on both sides cannot be a single insertion or deletion.
        let minimum = max(larger.count - smaller.count, smaller.isEmpty ? 0 : 2), budget = 4_000_000
        func fits(_ dist: Int) -> Bool {
            let ctx = min(prefix, dist) + min(suffix, dist)
            return removed.count + ctx + 1 <= budget / min(inserted.count + ctx + 1, 2 * dist + 1)
        }
        guard minimum <= budget, fits(minimum) else { return nil }
        if smaller.isEmpty || Set(smaller).isDisjoint(with: larger) {
            guard fits(removed.count + inserted.count) else { return nil }
            func inGap(_ unit: UInt16) -> Bool {
                removed.contains(unit) || inserted.contains(unit)
            }
            if prefix > 0 && inGap(base[prefix - 1]) || suffix > 0 && inGap(base[removed.endIndex]) { return nil }
            return [SourceEdit(range: removed.indices, replacement: Array(inserted))]
        }
        let start = max(0, prefix - 1), tail = max(0, suffix - 1)
        var frontier = MatchFrontier(
            base: base[start ..< base.count - tail], target: target[start ..< target.count - tail]
        )
        return frontier.uniqueEdits(while: fits)
    }

    /// Furthest matches per edit distance, grown one distance at a time so work follows the real difference.
    private struct MatchFrontier {
        let base: ArraySlice<UInt16>
        let target: ArraySlice<UInt16>
        var layerStarts: [Int] = []
        var matchedCounts: [Int32] = []

        func reach(_ removals: Int, _ insertions: Int) -> Int {
            guard removals >= 0, insertions >= 0 else { return -1 }
            let distance = removals + insertions
            return Int(matchedCounts[layerStarts[distance] + removals - max(0, distance - target.count)])
        }

        mutating func uniqueEdits(while fitsBudget: (Int) -> Bool) -> [SourceEdit]? {
            for distance in 0 ... base.count + target.count {
                guard fitsBudget(distance) else { break }
                layerStarts.append(matchedCounts.count)
                for removals in max(0, distance - target.count) ... min(distance, base.count) {
                    let insertions = distance - removals
                    let limit = min(base.count - removals, target.count - insertions)
                    let preceding = max(reach(removals - 1, insertions), reach(removals, insertions - 1))
                    var matches = min(limit, max(0, preceding))
                    while matches < limit,
                          base[base.startIndex + removals + matches] ==
                          target[target.startIndex + insertions + matches]
                    {
                        matches += 1
                    }
                    matchedCounts.append(Int32(matches))
                    if removals + matches == base.count, insertions + matches == target.count {
                        let first = edits(removals: removals, insertions: insertions, removingFirst: true)
                        let last = edits(removals: removals, insertions: insertions, removingFirst: false)
                        return first == last ? first : nil
                    }
                }
            }
            return nil
        }

        func edits(removals: Int, insertions: Int, removingFirst: Bool) -> [SourceEdit] {
            var removals = removals, insertions = insertions, matches = base.count - removals
            var endRow = base.endIndex, endColumn = target.endIndex
            var edits: [SourceEdit] = []
            while true {
                let row = base.startIndex + removals + matches
                let column = target.startIndex + insertions + matches
                let remove = reach(removals - 1, insertions) >= matches
                let insert = reach(removals, insertions - 1) >= matches
                if removingFirst, remove {
                    removals -= 1
                } else if !removingFirst, insert {
                    insertions -= 1
                } else if removals == 0 && insertions == 0 || matches > 0 && base[row - 1] == target[column - 1] {
                    if row < endRow || column < endColumn {
                        edits.append(SourceEdit(
                            range: row ..< endRow,
                            replacement: Array(target[column ..< endColumn])
                        ))
                    }
                    if removals == 0, insertions == 0 { return edits.reversed() }
                    matches -= 1
                    endRow = row - 1
                    endColumn = column - 1
                } else if remove {
                    removals -= 1
                } else {
                    insertions -= 1
                }
            }
        }
    }
}
