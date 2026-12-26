import Foundation
import MarkdownCore

/// Minimal UTF-16 diff that stays on surrogate and grapheme boundaries.
/// Scans UTF-8 byte slices directly to avoid per-character ObjC bridging.
enum IOSAuthoringSourceDiff {
    static func edit(from old: String, to new: String, selection: NSRange) -> MarkdownEditResult? {
        if ExactSourceText.matches(old, new) {
            return nil
        }
        var oldCopy = old
        var newCopy = new
        oldCopy.makeContiguousUTF8()
        newCopy.makeContiguousUTF8()

        let oldUTF16Length = utf16Length(of: oldCopy)
        guard let selectionEnd = checkedEnd(selection), selectionEnd <= oldUTF16Length else {
            return nil
        }
        let newUTF16Length = utf16Length(of: newCopy)

        let (rawPrefixBytes, rawSuffixBytes) = commonUTF8Affixes(oldCopy, newCopy)
        var prefixIdxOld = oldCopy.utf8.index(oldCopy.utf8.startIndex, offsetBy: rawPrefixBytes)
        var prefixIdxNew = newCopy.utf8.index(newCopy.utf8.startIndex, offsetBy: rawPrefixBytes)
        snapPrefixBackward(&prefixIdxOld, in: oldCopy, &prefixIdxNew, in: newCopy)

        let alignedPrefixBytes = oldCopy.utf8.distance(from: oldCopy.utf8.startIndex, to: prefixIdxOld)
        let maxSuffixBytes = min(oldCopy.utf8.count - alignedPrefixBytes, newCopy.utf8.count - alignedPrefixBytes)
        let clampedSuffixBytes = min(rawSuffixBytes, maxSuffixBytes)

        var suffixIdxOld = oldCopy.utf8.index(oldCopy.utf8.endIndex, offsetBy: -clampedSuffixBytes)
        var suffixIdxNew = newCopy.utf8.index(newCopy.utf8.endIndex, offsetBy: -clampedSuffixBytes)
        snapSuffixForward(&suffixIdxOld, in: oldCopy, &suffixIdxNew, in: newCopy)

        let prefixUTF16 = utf16Length(of: oldCopy, from: oldCopy.startIndex, to: prefixIdxOld)
        let suffixUTF16 = utf16Length(of: oldCopy, from: suffixIdxOld, to: oldCopy.endIndex)
        let oldMiddle = oldUTF16Length - prefixUTF16 - suffixUTF16
        let newMiddle = newUTF16Length - prefixUTF16 - suffixUTF16
        guard oldMiddle >= 0, newMiddle >= 0, oldMiddle > 0 || newMiddle > 0 else { return nil }

        let replacementRange = NSRange(location: prefixUTF16, length: oldMiddle)
        let replacement = String(newCopy[prefixIdxNew ..< suffixIdxNew])
        guard let mapped = mapSelection(
            selection,
            replacement: replacementRange,
            newMiddleLength: newMiddle,
            newLength: newUTF16Length
        ) else {
            return nil
        }
        return MarkdownEditResult(
            replacementRange: replacementRange,
            replacementString: replacement,
            newSelection: mapped
        )
    }

    static func mapSelection(
        _ selection: NSRange,
        replacement: NSRange,
        newMiddleLength: Int,
        newLength: Int
    ) -> NSRange? {
        guard let selectionEnd = checkedEnd(selection), let replacementEnd = checkedEnd(replacement) else {
            return nil
        }
        if selectionEnd <= replacement.location, selection.location < replacement.location {
            return fitted(selection, length: newLength)
        }
        if selection.location >= replacementEnd {
            let delta = newMiddleLength - replacement.length
            let (location, overflow) = selection.location.addingReportingOverflow(delta)
            guard !overflow, location >= 0 else { return nil }
            return fitted(NSRange(location: location, length: selection.length), length: newLength)
        }
        let (end, overflow) = replacement.location.addingReportingOverflow(newMiddleLength)
        guard !overflow else { return nil }
        return fitted(NSRange(location: end, length: 0), length: newLength)
    }

    private static func fitted(_ range: NSRange, length: Int) -> NSRange? {
        guard let end = checkedEnd(range), end <= length else { return nil }
        return range
    }

    private static func checkedEnd(_ range: NSRange) -> Int? {
        guard range.location >= 0, range.length >= 0 else { return nil }
        let (end, overflow) = range.location.addingReportingOverflow(range.length)
        return overflow ? nil : end
    }

    private static func commonUTF8Affixes(_ lhs: String, _ rhs: String) -> (prefix: Int, suffix: Int) {
        let result: (Int, Int)?? = lhs.utf8.withContiguousStorageIfAvailable { left in
            rhs.utf8.withContiguousStorageIfAvailable { right in
                let minCount = min(left.count, right.count)
                var prefix = 0
                while prefix < minCount, left[prefix] == right[prefix] {
                    prefix += 1
                }
                let maxSuffix = min(left.count - prefix, right.count - prefix)
                var suffix = 0
                while suffix < maxSuffix, left[left.count - 1 - suffix] == right[right.count - 1 - suffix] {
                    suffix += 1
                }
                return (prefix, suffix)
            }
        }
        return (result ?? nil) ?? (0, 0)
    }

    private static func isCharacterBoundary(_ index: String.Index, in text: String) -> Bool {
        if index == text.startIndex || index == text.endIndex {
            return true
        }
        return text.index(before: text.index(after: index)) == index
    }

    private static func floorCharacterIndex(_ index: String.Index, in text: String) -> String.Index {
        guard index > text.startIndex else { return text.startIndex }
        guard index < text.endIndex else { return text.endIndex }
        return text.index(before: text.index(after: index))
    }

    private static func snapPrefixBackward(
        _ lhsIndex: inout String.Index,
        in lhs: String,
        _ rhsIndex: inout String.Index,
        in rhs: String
    ) {
        while lhsIndex > lhs.startIndex {
            if isCharacterBoundary(lhsIndex, in: lhs), isCharacterBoundary(rhsIndex, in: rhs) {
                return
            }
            let steppedLhs = floorCharacterIndex(lhsIndex, in: lhs)
            let steppedRhs = floorCharacterIndex(rhsIndex, in: rhs)
            let targetBytes = min(
                lhs.utf8.distance(from: lhs.startIndex, to: steppedLhs),
                rhs.utf8.distance(from: rhs.startIndex, to: steppedRhs)
            )
            let currentBytes = lhs.utf8.distance(from: lhs.startIndex, to: lhsIndex)
            let nextBytes = targetBytes < currentBytes ? targetBytes : max(0, currentBytes - 1)
            lhsIndex = lhs.utf8.index(lhs.startIndex, offsetBy: nextBytes)
            rhsIndex = rhs.utf8.index(rhs.startIndex, offsetBy: nextBytes)
        }
    }

    private static func snapSuffixForward(
        _ lhsIndex: inout String.Index,
        in lhs: String,
        _ rhsIndex: inout String.Index,
        in rhs: String
    ) {
        while lhsIndex < lhs.endIndex, rhsIndex < rhs.endIndex {
            if isCharacterBoundary(lhsIndex, in: lhs), isCharacterBoundary(rhsIndex, in: rhs) {
                return
            }
            let nextLhs = lhsIndex < lhs.endIndex ? lhs.index(after: lhsIndex) : lhs.endIndex
            let nextRhs = rhsIndex < rhs.endIndex ? rhs.index(after: rhsIndex) : rhs.endIndex
            let remaining = min(
                lhs.utf8.distance(from: nextLhs, to: lhs.endIndex),
                rhs.utf8.distance(from: nextRhs, to: rhs.endIndex)
            )
            let currentRemaining = lhs.utf8.distance(from: lhsIndex, to: lhs.endIndex)
            let targetRemaining = remaining < currentRemaining ? remaining : max(0, currentRemaining - 1)
            lhsIndex = lhs.utf8.index(lhs.endIndex, offsetBy: -targetRemaining)
            rhsIndex = rhs.utf8.index(rhs.endIndex, offsetBy: -targetRemaining)
        }
    }

    private static func utf16Length(of text: String) -> Int {
        text.utf8.withContiguousStorageIfAvailable { countUTF16($0) } ?? text.utf16.count
    }

    private static func utf16Length(of text: String, from start: String.Index, to end: String.Index) -> Int {
        guard start < end else { return 0 }
        let startOffset = text.utf8.distance(from: text.startIndex, to: start)
        let endOffset = text.utf8.distance(from: text.startIndex, to: end)
        return text.utf8.withContiguousStorageIfAvailable { buffer in
            countUTF16(UnsafeBufferPointer(rebasing: buffer[startOffset ..< endOffset]))
        } ?? text.utf16.distance(from: start, to: end)
    }

    @inline(__always)
    private static func countUTF16(_ bytes: UnsafeBufferPointer<UInt8>) -> Int {
        var total = 0
        for byte in bytes {
            if byte < 0x80 {
                total += 1
            } else if byte >= 0xF0 {
                total += 2
            } else if byte >= 0xC0 {
                total += 1
            }
        }
        return total
    }

    /// The start of the grapheme that contains UTF-16 `offset`.
    static func floor(_ offset: Int, in text: String) -> Int {
        let units = text.utf16
        guard offset > 0 else { return 0 }
        guard let index = units.index(units.startIndex, offsetBy: offset, limitedBy: units.endIndex),
              index < units.endIndex
        else { return units.count }
        let start = text.index(before: text.index(after: index))
        return units.distance(from: units.startIndex, to: start)
    }
}
