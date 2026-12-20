import Foundation

extension NSString {
    func isScalarBoundary(at offset: Int) -> Bool {
        let count = length
        guard offset >= 0, offset <= count else { return false }
        if offset == 0 || offset == count { return true }
        return !UTF16.isTrailSurrogate(character(at: offset)) || !UTF16.isLeadSurrogate(character(at: offset - 1))
    }
}

public extension NSRange {
    func fits(inUTF16Length limit: Int) -> Bool {
        location != NSNotFound && location >= 0 && location <= limit && length >= 0 && length <= limit - location
    }

    func clipped(toUTF16Length limit: Int) -> NSRange {
        let start = min(max(0, location), max(0, limit))
        guard length > 0, start < limit else { return NSRange(location: start, length: 0) }
        let available = location < 0 ? max(0, length + location) : length
        return NSRange(location: start, length: min(available, limit - start))
    }
}
