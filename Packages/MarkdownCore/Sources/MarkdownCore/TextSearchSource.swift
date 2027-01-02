internal import SourceTextBuffers
import CoreFoundation
import Foundation

/// The searched text, in the form each kind of reader needs.
final class TextSearchSource {
    let text: String
    /// Whether `text` is contiguous UTF-8 without any non-ASCII byte.
    let isASCII: Bool
    /// What Foundation searches. This has to stay the string's own bridged form: beyond 64 units
    /// Foundation finds digits such as `²`, `①` or `１` for an ASCII digit in UTF-16 storage, but
    /// not in a bridged Swift string, so searching `storage` would add matches.
    let bridged: NSString
    /// The same units for everything that reads by offset. A bridged Swift string keeps its UTF-8
    /// storage, so with any non-ASCII character each read has to find its place again; such text
    /// is copied into UTF-16 storage, once and only when something reads it, because most searched
    /// files have no match. Text that came from an `NSString` already has random access.
    private(set) lazy var storage = keepsUTF8 ? copyingUTF16() : bridged

    private let keepsUTF8: Bool

    init(_ text: String) {
        let contiguousIsASCII = text.utf8.withContiguousStorageIfAvailable {
            plainsong_is_ascii($0.baseAddress, $0.count)
        }
        self.text = text
        isASCII = contiguousIsASCII == true
        keepsUTF8 = contiguousIsASCII == false
        bridged = text as NSString
    }

    private func copyingUTF16() -> NSString {
        let length = bridged.length
        guard let memory = malloc(length * MemoryLayout<unichar>.stride) else { return bridged }
        let units = memory.bindMemory(to: unichar.self, capacity: length)
        bridged.getCharacters(units, range: NSRange(location: 0, length: length))
        return NSString(charactersNoCopy: units, length: length, freeWhenDone: true)
    }
}

/// Reads single UTF-16 units of an immutable string without a message send for each one.
struct TextSearchUnitReader {
    let length: Int
    /// Owns the memory that `buffer` points into.
    private let storage: NSString
    private var buffer = CFStringInlineBuffer()

    init(_ storage: NSString) {
        self.storage = storage
        length = storage.length
        CFStringInitInlineBuffer(storage as CFString, &buffer, CFRange(location: 0, length: length))
    }

    /// The unit at `location`, which must lie inside the string.
    mutating func unit(at location: Int) -> UInt16 {
        defer { withExtendedLifetime(storage) {} }
        return CFStringGetCharacterFromInlineBuffer(&buffer, location)
    }
}
