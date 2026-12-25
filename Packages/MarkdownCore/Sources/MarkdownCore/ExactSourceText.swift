internal import SourceTextBuffers
import Foundation

/// Literal source-text equality without Unicode normalization.
public enum ExactSourceText {
    public static func matches(storage: NSString, source: String) -> Bool {
        let candidate = source as NSString
        let length = storage.length
        guard length == candidate.length else { return false }
        guard length >= 4096 else { return storage.compare(source, options: .literal) == .orderedSame }
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 8192) { buffer in
            let left = buffer.baseAddress!
            let right = left + 4096
            var offset = 0
            while offset < length {
                let count = min(length - offset, 4096)
                let range = NSRange(location: offset, length: count)
                storage.getCharacters(left, range: range)
                candidate.getCharacters(right, range: range)
                if memcmp(left, right, count * MemoryLayout<UInt16>.size) != 0 { return false }
                offset += count
            }
            return true
        }
    }

    public static func matches(_ lhs: String, _ rhs: String) -> Bool {
        if let matches = nativeUTF8Matches(lhs, rhs) { return matches }
        return (lhs as NSString).compare(rhs, options: .literal) == .orderedSame
    }

    public static func nativeUTF8Matches(_ lhs: String, _ rhs: String) -> Bool? {
        lhs.utf8.withContiguousStorageIfAvailable { left in
            rhs.utf8.withContiguousStorageIfAvailable { right in
                left.count == right.count
                    && (left.isEmpty || memcmp(left.baseAddress!, right.baseAddress!, left.count) == 0)
            }
        } ?? nil
    }

    /// Hybrid SIMD ASCII + inline UTF-8 copy of `text`. Uses exact-size output for pure ASCII
    /// and resumes SIMD immediately after any non-ASCII scalar without a 3x full-doc allocation.
    /// Returns `nil` if `text` contains an unpaired surrogate.
    public static func nativeCopy(of text: NSString) -> String? {
        let length = text.length
        guard length > 0 else { return "" }
        let chunkUnits = min(length, 8192)
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: chunkUnits) { units in
            if length <= 4096 {
                text.getCharacters(units.baseAddress!, range: NSRange(location: 0, length: length))
                var valid = true
                let output = String(unsafeUninitializedCapacity: length * 3) { dst in
                    let written = plainsong_utf16_to_utf8(units.baseAddress!, length, dst.baseAddress!)
                    valid = written >= 0
                    return valid ? written : 0
                }
                return valid ? output : nil
            }
            // Fast path: stream leading ASCII straight into an exact-size String buffer.
            var copied = 0
            var result = String(unsafeUninitializedCapacity: length) { dst in
                while copied < length {
                    let count = min(length - copied, chunkUnits)
                    text.getCharacters(units.baseAddress!, range: NSRange(location: copied, length: count))
                    let ascii = plainsong_copy_ascii(units.baseAddress!, dst.baseAddress! + copied, count)
                    copied += ascii
                    if ascii < count { break }
                }
                return copied
            }
            if copied == length { return result }
            return appendHybridUnicode(of: text, from: copied, length: length, units: units, into: &result)
                ? result : nil
        }
    }

    private static func appendHybridUnicode(
        of text: NSString,
        from start: Int,
        length: Int,
        units: UnsafeMutableBufferPointer<UInt16>,
        into result: inout String
    ) -> Bool {
        let remaining = length - start
        var bytes: [UInt8] = []
        bytes.reserveCapacity(remaining + min(remaining / 4, 65536))
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: units.count * 3) { encoded in
            var offset = start
            while offset < length {
                var count = min(length - offset, units.count)
                text.getCharacters(units.baseAddress!, range: NSRange(location: offset, length: count))
                if offset + count < length, UTF16.isLeadSurrogate(units[count - 1]) {
                    count -= 1
                }
                let written = plainsong_utf16_to_utf8(units.baseAddress!, count, encoded.baseAddress!)
                guard written >= 0 else { return false }
                bytes.append(contentsOf: UnsafeBufferPointer(start: encoded.baseAddress!, count: written))
                offset += count
            }
            guard let tail = String(bytes: bytes, encoding: .utf8) else { return false }
            result.append(tail)
            return true
        }
    }
}
