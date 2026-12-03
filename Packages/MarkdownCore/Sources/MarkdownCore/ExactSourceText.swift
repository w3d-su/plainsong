internal import SourceTextBuffers
import Foundation

/// Literal source-text equality without Unicode normalization.
///
/// Swift `String` equality treats canonically equivalent Unicode as equal. Editor source
/// state instead needs the exact UTF-16 code-unit sequence so byte-different input still
/// propagates through versioning, dirty tracking, and App bindings. Foundation's literal
/// comparison keeps that contract for bridged strings; two native strings compare bytes.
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
        if let matches = nativeUTF8Matches(lhs, rhs) {
            return matches
        }
        return (lhs as NSString).compare(rhs, options: .literal) == .orderedSame
    }

    /// Native strings are valid Unicode, so exact UTF-16 equality is exact UTF-8 byte
    /// equality. `nil` when either side is a bridged (foreign) string.
    public static func nativeUTF8Matches(_ lhs: String, _ rhs: String) -> Bool? {
        let matches = lhs.utf8.withContiguousStorageIfAvailable { left in
            rhs.utf8.withContiguousStorageIfAvailable { right in
                left.count == right.count
                    && (left.isEmpty || memcmp(left.baseAddress!, right.baseAddress!, left.count) == 0)
            }
        }
        return matches ?? nil
    }

    /// A native UTF-8 copy of `text`, such as an `NSTextStorage` string.
    ///
    /// A bridged string is foreign to Swift: each `==` on it, which SwiftUI runs on
    /// bindings, `onChange` values and view inputs, takes the normalizing slow path one
    /// `characterAtIndex:` at a time (tens of milliseconds to seconds for 1 MiB). Native
    /// strings compare with a byte prefix scan. Returns `nil` when `text` contains an
    /// unpaired surrogate, which a native string cannot represent exactly.
    ///
    /// Large ASCII text fits directly in an exact-size native buffer. Other text uses
    /// CoreFoundation's lossless conversion, including its refusal of unpaired surrogates.
    public static func nativeCopy(of text: NSString) -> String? {
        let string = text as CFString
        let length = CFStringGetLength(string)
        guard length > 0 else { return "" }
        guard length >= 4096 else { return unicodeSuffix(of: string, from: 0, length: length) }
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: min(length, 8192)) { units in
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 256) { sample in
                text.getCharacters(units.baseAddress!, range: NSRange(location: 0, length: sample.count))
                var copied = plainsong_copy_ascii(units.baseAddress!, sample.baseAddress!, sample.count)
                if copied < sample.count {
                    let prefix = UnsafeBufferPointer(start: sample.baseAddress, count: copied)
                    return unicodeSuffix(of: string, from: copied, length: length, prefix: prefix)
                }
                var result = String(unsafeUninitializedCapacity: length) { output in
                    output.baseAddress!.initialize(from: sample.baseAddress!, count: copied)
                    while copied < length {
                        let count = min(length - copied, units.count)
                        text.getCharacters(units.baseAddress!, range: NSRange(location: copied, length: count))
                        let ascii = plainsong_copy_ascii(units.baseAddress!, output.baseAddress! + copied, count)
                        copied += ascii
                        if ascii < count { break }
                    }
                    return copied
                }
                if copied < length {
                    guard let suffix = unicodeSuffix(of: string, from: copied, length: length) else { return nil }
                    result.append(suffix)
                }
                return result
            }
        }
    }

    private static func unicodeSuffix(
        of string: CFString, from offset: Int, length: Int, prefix: UnsafeBufferPointer<UInt8>? = nil
    ) -> String? {
        let range = CFRange(location: offset, length: length - offset)
        let prefixLength = prefix?.count ?? 0
        var complete = false
        let result = String(unsafeUninitializedCapacity: prefixLength + range.length * 3) { output in
            if let start = prefix?.baseAddress {
                output.baseAddress!.initialize(from: start, count: prefixLength)
            }
            var written = 0
            let converted = CFStringGetBytes(
                string, range, CFStringBuiltInEncodings.UTF8.rawValue, 0, false,
                output.baseAddress! + prefixLength, output.count - prefixLength, &written
            )
            complete = converted == range.length
            return complete ? prefixLength + written : 0
        }
        return complete ? result : nil
    }
}
