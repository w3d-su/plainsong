import Foundation
import MarkdownCore
import WorkspaceKitIOS

/// Minimal UTF-16 diff that stays on surrogate and grapheme boundaries.
enum IOSAuthoringSourceDiff {
    static func edit(from old: String, to new: String, selection: NSRange) -> MarkdownEditResult? {
        if ExactSourceText.matches(old, new) { return nil }
        var oldCopy = old
        var newCopy = new
        oldCopy.makeContiguousUTF8()
        newCopy.makeContiguousUTF8()
        let oldUTF16 = utf16Length(of: oldCopy)
        guard let selectionEnd = checkedEnd(selection), selectionEnd <= oldUTF16 else { return nil }
        let newUTF16 = utf16Length(of: newCopy)
        let (rawPrefix, rawSuffix) = commonUTF8Affixes(oldCopy, newCopy)
        var prefixOld = oldCopy.utf8.index(oldCopy.utf8.startIndex, offsetBy: rawPrefix)
        var prefixNew = newCopy.utf8.index(newCopy.utf8.startIndex, offsetBy: rawPrefix)
        snapPrefixBackward(&prefixOld, in: oldCopy, &prefixNew, in: newCopy)
        let prefixBytes = oldCopy.utf8.distance(from: oldCopy.utf8.startIndex, to: prefixOld)
        let clampedSuffix = min(rawSuffix, min(oldCopy.utf8.count - prefixBytes, newCopy.utf8.count - prefixBytes))
        var suffixOld = oldCopy.utf8.index(oldCopy.utf8.endIndex, offsetBy: -clampedSuffix)
        var suffixNew = newCopy.utf8.index(newCopy.utf8.endIndex, offsetBy: -clampedSuffix)
        snapSuffixForward(&suffixOld, in: oldCopy, &suffixNew, in: newCopy)
        let prefixUTF16 = utf16Length(of: oldCopy, from: oldCopy.startIndex, to: prefixOld)
        let suffixUTF16 = utf16Length(of: oldCopy, from: suffixOld, to: oldCopy.endIndex)
        let oldMid = oldUTF16 - prefixUTF16 - suffixUTF16
        let newMid = newUTF16 - prefixUTF16 - suffixUTF16
        guard oldMid >= 0, newMid >= 0, oldMid > 0 || newMid > 0 else { return nil }
        let range = NSRange(location: prefixUTF16, length: oldMid)
        guard let mapped = mapSelection(
            selection, replacement: range, newMiddleLength: newMid, newLength: newUTF16
        ) else { return nil }
        return MarkdownEditResult(
            replacementRange: range, replacementString: String(newCopy[prefixNew ..< suffixNew]), newSelection: mapped
        )
    }

    static func mapSelection(
        _ selection: NSRange, replacement: NSRange, newMiddleLength: Int, newLength: Int
    ) -> NSRange? {
        guard let selEnd = checkedEnd(selection), let repEnd = checkedEnd(replacement) else { return nil }
        if selEnd <= replacement.location, selection.location < replacement.location {
            return checkedEnd(selection).map { $0 <= newLength } == true ? selection : nil
        }
        if selection.location >= repEnd {
            let (loc, overflow) = selection.location.addingReportingOverflow(newMiddleLength - replacement.length)
            guard !overflow, loc >= 0 else { return nil }
            let moved = NSRange(location: loc, length: selection.length)
            return checkedEnd(moved).map { $0 <= newLength } == true ? moved : nil
        }
        let (end, overflow) = replacement.location.addingReportingOverflow(newMiddleLength)
        guard !overflow, end <= newLength else { return nil }
        return NSRange(location: end, length: 0)
    }

    /// The start of the grapheme that contains UTF-16 `offset`. Only the grapheme at the
    /// offset is inspected: an array of every boundary cost 8 bytes per character of a
    /// document on the main actor for each frontmatter commit.
    static func floor(_ offset: Int, in text: String) -> Int {
        let units = text.utf16
        guard offset > 0 else { return 0 }
        guard let idx = units.index(units.startIndex, offsetBy: offset, limitedBy: units.endIndex), idx < units.endIndex
        else { return units.count }
        return units.distance(from: units.startIndex, to: text.index(before: text.index(after: idx)))
    }

    private static func checkedEnd(_ range: NSRange) -> Int? {
        guard range.location >= 0, range.length >= 0 else { return nil }
        let (end, overflow) = range.location.addingReportingOverflow(range.length)
        return overflow ? nil : end
    }

    private static func commonUTF8Affixes(_ lhs: String, _ rhs: String) -> (prefix: Int, suffix: Int) {
        let res: (Int, Int)?? = lhs.utf8.withContiguousStorageIfAvailable { left in
            rhs.utf8.withContiguousStorageIfAvailable { right in
                let limit = min(left.count, right.count)
                var prefix = 0
                while prefix < limit, left[prefix] == right[prefix] {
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
        return (res ?? nil) ?? (0, 0)
    }

    private static func isCharBoundary(_ index: String.Index, in text: String) -> Bool {
        index == text.startIndex || index == text.endIndex || text.index(before: text.index(after: index)) == index
    }

    private static func snapPrefixBackward(
        _ lhsIdx: inout String.Index, in lhs: String, _ rhsIdx: inout String.Index, in rhs: String
    ) {
        while lhsIdx > lhs.startIndex {
            if isCharBoundary(lhsIdx, in: lhs), isCharBoundary(rhsIdx, in: rhs) { return }
            let lhsFloor = lhsIdx < lhs.endIndex ? lhs.index(before: lhs.index(after: lhsIdx)) : lhs.endIndex
            let rhsFloor = rhsIdx < rhs.endIndex ? rhs.index(before: rhs.index(after: rhsIdx)) : rhs.endIndex
            let lhsDist = lhs.utf8.distance(from: lhs.startIndex, to: lhsFloor)
            let rhsDist = rhs.utf8.distance(from: rhs.startIndex, to: rhsFloor)
            let target = min(lhsDist, rhsDist)
            let current = lhs.utf8.distance(from: lhs.startIndex, to: lhsIdx)
            let next = target < current ? target : max(0, current - 1)
            lhsIdx = lhs.utf8.index(lhs.startIndex, offsetBy: next)
            rhsIdx = rhs.utf8.index(rhs.startIndex, offsetBy: next)
        }
    }

    private static func snapSuffixForward(
        _ lhsIdx: inout String.Index, in lhs: String, _ rhsIdx: inout String.Index, in rhs: String
    ) {
        while lhsIdx < lhs.endIndex, rhsIdx < rhs.endIndex {
            if isCharBoundary(lhsIdx, in: lhs), isCharBoundary(rhsIdx, in: rhs) { return }
            let remaining = min(
                lhs.utf8.distance(from: lhs.index(after: lhsIdx), to: lhs.endIndex),
                rhs.utf8.distance(from: rhs.index(after: rhsIdx), to: rhs.endIndex)
            )
            let current = lhs.utf8.distance(from: lhsIdx, to: lhs.endIndex)
            let target = remaining < current ? remaining : max(0, current - 1)
            lhsIdx = lhs.utf8.index(lhs.endIndex, offsetBy: -target)
            rhsIdx = rhs.utf8.index(rhs.endIndex, offsetBy: -target)
        }
    }

    private static func utf16Length(
        of text: String, from start: String.Index? = nil, to end: String.Index? = nil
    ) -> Int {
        let lower = start ?? text.startIndex
        let upper = end ?? text.endIndex
        guard lower < upper else { return 0 }
        let startOff = text.utf8.distance(from: text.startIndex, to: lower)
        let endOff = text.utf8.distance(from: text.startIndex, to: upper)
        return text.utf8.withContiguousStorageIfAvailable { buf in
            var total = 0
            for byte in buf[startOff ..< endOff] {
                if byte < 0x80 || (byte >= 0xC0 && byte < 0xF0) {
                    total += 1
                } else if byte >= 0xF0 {
                    total += 2
                }
            }
            return total
        } ?? text.utf16.distance(from: lower, to: upper)
    }
}
