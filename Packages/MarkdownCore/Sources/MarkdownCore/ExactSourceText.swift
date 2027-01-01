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
                let cnt = min(len - off, 4096), rng = NSRange(location: off, length: cnt)
                storage.getCharacters(left, range: rng); cand.getCharacters(right, range: rng)
                if memcmp(left, right, cnt * MemoryLayout<UInt16>.size) != 0 { return false }
                off += cnt
            }
            return true
        }
    }

    public static func matches(_ lhs: String, _ rhs: String) -> Bool {
        nativeUTF8Matches(lhs, rhs) ?? ((lhs as NSString).compare(rhs, options: .literal) == .orderedSame)
    }

    public static func nativeUTF8Matches(_ lhs: String, _ rhs: String) -> Bool? {
        lhs.utf8.withContiguousStorageIfAvailable { lBuf in
            rhs.utf8.withContiguousStorageIfAvailable { rBuf in
                lBuf.count == rBuf
                    .count && (lBuf.isEmpty || memcmp(lBuf.baseAddress!, rBuf.baseAddress!, lBuf.count) == 0)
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
                text.getCharacters(units.baseAddress!, range: NSRange(location: 0, length: len))
                var valid = true
                let out = String(unsafeUninitializedCapacity: len * 3) { dst in
                    let written = plainsong_utf16_to_utf8(units.baseAddress!, len, dst.baseAddress!)
                    valid = written >= 0; return valid ? written : 0
                }
                return valid ? out : nil
            }
            text.getCharacters(units.baseAddress!, range: NSRange(location: 0, length: 256))
            if (0 ..< 256).contains(where: { units[$0] >= 0x80 }) {
                return encodeUTF8Tail(of: text, from: 0, length: len, units: units)
            }
            var copied = 0
            var result = String(unsafeUninitializedCapacity: len) { dst in
                while copied < len {
                    let cnt = min(len - copied, chunk)
                    text.getCharacters(units.baseAddress!, range: NSRange(location: copied, length: cnt))
                    let ascii = plainsong_copy_ascii(units.baseAddress!, dst.baseAddress! + copied, cnt)
                    copied += ascii; if ascii < cnt { break }
                }
                return copied
            }
            if copied == len { return result }
            guard let tail = encodeUTF8Tail(of: text, from: copied, length: len - copied, units: units)
            else { return nil }
            result.append(tail); return result
        }
    }

    private static func encodeUTF8Tail(
        of text: NSString, from start: Int, length: Int, units: UnsafeMutableBufferPointer<UInt16>
    ) -> String? {
        var bytes: [UInt8] = []; bytes.reserveCapacity(length + min(length / 4, 65536))
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: units.count * 3) { encoded -> String? in
            var off = 0
            while off < length {
                var cnt = min(length - off, units.count)
                text.getCharacters(units.baseAddress!, range: NSRange(location: start + off, length: cnt))
                if off + cnt < length, UTF16.isLeadSurrogate(units[cnt - 1]) { cnt -= 1 }
                let written = plainsong_utf16_to_utf8(units.baseAddress!, cnt, encoded.baseAddress!)
                guard written >= 0 else { return nil }
                bytes.append(contentsOf: UnsafeBufferPointer(start: encoded.baseAddress!, count: written))
                off += cnt
            }
            return String(bytes: bytes, encoding: .utf8)
        }
    }
}

public extension ExactSourceText {
    static func reconciling(base: String, current: String, proposed: String) -> String? {
        if matches(current, base) { return proposed }
        if matches(proposed, base) || matches(current, proposed) { return current }
        if let trimmed = base.utf8.withContiguousStorageIfAvailable({ bBuf in
            current.utf8.withContiguousStorageIfAvailable { cBuf in
                proposed.utf8.withContiguousStorageIfAvailable { reconcileWindow(bBuf, cBuf, $0) } ?? nil
            } ?? nil
        }) ?? nil { return trimmed }
        return reconcileUTF16(Array(base.utf16), Array(current.utf16), Array(proposed.utf16))
    }

    private static func commonTrimBounds(
        _ baseBuf: UnsafeBufferPointer<UInt8>, _ curBuf: UnsafeBufferPointer<UInt8>,
        _ propBuf: UnsafeBufferPointer<UInt8>
    ) -> (keepPre: Int, keepSuf: Int)? {
        let minLen = min(baseBuf.count, min(curBuf.count, propBuf.count))
        guard minLen >= 256 else { return nil }
        var pre = (0 ..< minLen).first { baseBuf[$0] != curBuf[$0] || baseBuf[$0] != propBuf[$0] } ?? minLen
        while pre > 0, (baseBuf[pre] & 0xC0) == 0x80 {
            pre -= 1
        }
        let maxSuf = minLen - pre
        var suf = (0 ..< maxSuf).first {
            let bEnd = baseBuf.count - 1 - $0
            return baseBuf[bEnd] != curBuf[curBuf.count - 1 - $0] || baseBuf[bEnd] != propBuf[propBuf.count - 1 - $0]
        } ?? maxSuf
        while suf > 0, (baseBuf[baseBuf.count - suf] & 0xC0) == 0x80 {
            suf -= 1
        }
        let margin = max(baseBuf.count + curBuf.count, baseBuf.count + propBuf.count) - 2 * (pre + suf) + 2
        let keepPre = stepScalars(baseBuf, from: pre, forward: false, count: margin)
        let keepSuf = baseBuf.count - stepScalars(baseBuf, from: baseBuf.count - suf, forward: true, count: margin)
        return (keepPre > 0 || keepSuf > 0) ? (keepPre, keepSuf) : nil
    }

    private static func stepScalars(
        _ buf: UnsafeBufferPointer<UInt8>, from pos: Int, forward: Bool, count: Int
    ) -> Int {
        var idx = pos, rem = count
        while forward ? (idx < buf.count && (rem > 0 || (buf[idx] & 0xC0) == 0x80)) : (idx > 0 && rem > 0) {
            if !forward { idx -= 1 }
            if (buf[idx] & 0xC0) != 0x80 { rem -= 1 }
            if forward { idx += 1 }
        }
        return idx
    }

    private static func reconcileWindow(
        _ baseBuf: UnsafeBufferPointer<UInt8>, _ curBuf: UnsafeBufferPointer<UInt8>,
        _ propBuf: UnsafeBufferPointer<UInt8>
    ) -> String?? {
        guard let (keepPre, keepSuf) = commonTrimBounds(baseBuf, curBuf, propBuf) else { return nil }
        let toU16: (UnsafeBufferPointer<UInt8>) -> [UInt16]? = {
            String(bytes: $0[keepPre ..< ($0.count - keepSuf)], encoding: .utf8).map { Array($0.utf16) }
        }
        guard let bU16 = toU16(baseBuf), let cU16 = toU16(curBuf), let pU16 = toU16(propBuf) else { return nil }
        guard let mid = reconcileUTF16(bU16, cU16, pU16) else { return .some(nil) }
        var midCopy = mid; midCopy.makeContiguousUTF8()
        return .some(midCopy.withUTF8 { midBuf in
            String(unsafeUninitializedCapacity: keepPre + midBuf.count + keepSuf) { dst in
                let out = dst.baseAddress!
                if keepPre > 0 { memcpy(out, baseBuf.baseAddress!, keepPre) }
                if !midBuf.isEmpty { memcpy(out + keepPre, midBuf.baseAddress!, midBuf.count) }
                let tail = baseBuf.baseAddress! + baseBuf.count - keepSuf
                if keepSuf > 0 { memcpy(out + keepPre + midBuf.count, tail, keepSuf) }
                return keepPre + midBuf.count + keepSuf
            }
        })
    }

    private static func reconcileUTF16(_ baseU: [UInt16], _ curU: [UInt16], _ propU: [UInt16]) -> String? {
        guard let curRaw = sourceEdits(from: baseU, to: curU),
              let propRaw = sourceEdits(from: baseU, to: propU) else { return nil }
        var merged = curRaw.map { widenSurrogates($0, in: baseU) }
        for edit in propRaw.map({ widenSurrogates($0, in: baseU) }) where !merged.contains(edit) {
            guard !merged.contains(where: { conflicts($0, edit) }) else { return nil }
            merged.append(edit)
        }
        var out = baseU
        for edit in merged.sorted(by: {
            $0.range.lowerBound != $1.range.lowerBound ? $0.range.lowerBound > $1.range.lowerBound
                : $0.range.upperBound > $1.range.upperBound
        }) {
            out.replaceSubrange(edit.range, with: edit.replacement)
        }
        return String(decoding: out, as: UTF16.self)
    }

    private struct SourceEdit: Equatable { let range: Range<Int>; let replacement: [UInt16] }

    private static func widenSurrogates(_ edit: SourceEdit, in base: [UInt16]) -> SourceEdit {
        func splits(_ at: Int) -> Bool {
            at > 0 && at < base.count && UTF16.isLeadSurrogate(base[at - 1]) && UTF16.isTrailSurrogate(base[at])
        }
        var low = edit.range.lowerBound, high = edit.range.upperBound, rep = edit.replacement
        if splits(low) { low -= 1; rep.insert(base[low], at: 0) }
        if splits(high) { rep.append(base[high]); high += 1 }
        return SourceEdit(range: low ..< high, replacement: rep)
    }

    private static func conflicts(_ lhs: SourceEdit, _ rhs: SourceEdit) -> Bool {
        let lRng = lhs.range, rRng = rhs.range
        if lRng.isEmpty, rRng.isEmpty { return lRng.lowerBound == rRng.lowerBound }
        if lRng.isEmpty { return rRng.lowerBound < lRng.lowerBound && lRng.lowerBound < rRng.upperBound }
        if rRng.isEmpty { return lRng.lowerBound < rRng.lowerBound && rRng.lowerBound < lRng.upperBound }
        return lRng.overlaps(rRng)
    }

    private static func sourceEdits(from base: [UInt16], to target: [UInt16]) -> [SourceEdit]? {
        let shorter = min(base.count, target.count)
        let prefix = (0 ..< shorter).first { base[$0] != target[$0] } ?? shorter
        let maxSuf = shorter - prefix
        let suffix = (0 ..< maxSuf).first { base[base.count - $0 - 1] != target[target.count - $0 - 1] } ?? maxSuf
        let removed = base[prefix ..< base.count - suffix], inserted = target[prefix ..< target.count - suffix]
        let minimum = abs(removed.count - inserted.count), budget = 4_000_000
        func fits(_ dist: Int) -> Bool {
            let ctx = min(prefix, dist) + min(suffix, dist)
            return removed.count + ctx + 1 <= budget / min(inserted.count + ctx + 1, 2 * dist + 1)
        }
        guard minimum <= budget, fits(minimum) else { return nil }
        if removed.isEmpty || inserted.isEmpty {
            let gap = removed.isEmpty ? inserted : removed
            if (removed.startIndex > 0 && gap.contains(base[removed.startIndex - 1]))
                || (removed.endIndex < base.count && gap.contains(base[removed.endIndex])) { return nil }
            return [SourceEdit(range: removed.startIndex ..< removed.endIndex, replacement: Array(inserted))]
        }
        var maximum = min(budget, removed.count + inserted.count)
        if !fits(maximum) {
            var low = minimum
            while maximum - low > 1 {
                let mid = (low + maximum) / 2; if fits(mid) { low = mid } else { maximum = mid }
            }
            maximum = low
        }
        var dist = max(1, minimum)
        while dist <= maximum {
            let start = prefix - min(prefix, dist), tail = suffix - min(suffix, dist)
            let band = EditDistances(
                base: base[start ..< base.count - tail], target: target[start ..< target.count - tail], limit: dist
            )
            if band.cost(band.base.count, band.target.count) <= dist {
                let first = band.edits(removingFirst: true)
                return first == band.edits(removingFirst: false) ? first : nil
            }
            if dist == maximum { break }
            dist = min(maximum, dist * 2)
        }
        return nil
    }

    private struct EditDistances {
        let base: ArraySlice<UInt16>, target: ArraySlice<UInt16>, limit: Int, width: Int
        private var costs: [Int32]

        init(base: ArraySlice<UInt16>, target: ArraySlice<UInt16>, limit: Int) {
            self.base = base; self.target = target; self.limit = limit
            width = min(target.count + 1, limit * 2 + 1)
            costs = Array(repeating: 0, count: (base.count + 1) * width)
            for row in 0 ... base.count {
                let start = max(0, row - limit)
                for col in start ... min(target.count, row + limit) {
                    let val = (row == 0 || col == 0) ? row + col
                        : base[base.startIndex + row - 1] == target[target.startIndex + col - 1]
                        ? cost(row - 1, col - 1) : min(cost(row - 1, col), cost(row, col - 1)) + 1
                    costs[row * width + col - start] = Int32(val)
                }
            }
        }

        func cost(_ row: Int, _ col: Int) -> Int {
            abs(row - col) <= limit ? Int(costs[row * width + col - max(0, row - limit)]) : limit + 1
        }

        func edits(removingFirst: Bool) -> [SourceEdit] {
            var row = base.count, col = target.count, endRow = row, endCol = col, edits: [SourceEdit] = []
            func finish() {
                guard row < endRow || col < endCol else { return }
                let rng = (base.startIndex + row) ..< (base.startIndex + endRow)
                let rep = Array(target[(target.startIndex + col) ..< (target.startIndex + endCol)])
                edits.append(SourceEdit(range: rng, replacement: rep))
            }
            while row > 0 || col > 0 {
                let dist = cost(row, col)
                let rem = row > 0 && cost(row - 1, col) + 1 == dist, ins = col > 0 && cost(row, col - 1) + 1 == dist
                if removingFirst ? rem : ins {
                    if removingFirst { row -= 1 } else { col -= 1 }
                } else if row > 0, col > 0, base[base.startIndex + row - 1] == target[target.startIndex + col - 1],
                          cost(row - 1, col - 1) == dist
                {
                    finish(); row -= 1; col -= 1; endRow = row; endCol = col
                } else if rem { row -= 1 } else { col -= 1 }
            }
            finish()
            return edits.reversed()
        }
    }
}
