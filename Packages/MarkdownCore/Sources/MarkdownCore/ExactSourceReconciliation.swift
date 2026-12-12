/// Three-way reconciliation for editor publications that were based on an older model
/// revision. Work is performed on literal UTF-16 code units so source identity is never
/// normalized. The normal typing path does not call this helper; it is reserved for a
/// stale publication after another accepted mutation advanced the session.
public extension ExactSourceText {
    static func reconciling(
        base: String,
        current: String,
        proposed: String
    ) -> String? {
        if matches(current, base) {
            return proposed
        }
        if matches(proposed, base) || matches(current, proposed) {
            return current
        }

        let baseUnits = Array(base.utf16)
        let currentUnits = Array(current.utf16)
        let proposedUnits = Array(proposed.utf16)
        guard let currentUnitEdits = sourceEdits(from: baseUnits, to: currentUnits),
              let proposedUnitEdits = sourceEdits(from: baseUnits, to: proposedUnits)
        else {
            return nil
        }
        // A unit diff can change one half of a surrogate pair. Two such edits to the same
        // pair do not overlap as units and would merge into a scalar neither side wrote,
        // so each edit is widened to the whole pair and then conflicts like any overlap.
        let edits = (currentUnitEdits + proposedUnitEdits).map { coveringWholeSurrogatePairs($0, in: baseUnits) }
        let ordered = edits.sorted { left, right in
            (left.range.lowerBound, left.range.upperBound) < (right.range.lowerBound, right.range.upperBound)
        }
        var mergedUnits: [UInt16] = []
        var previous: SourceEdit?
        var cursor = 0
        for edit in ordered {
            if edit == previous { continue }
            if edit.range.lowerBound < cursor || edit.range.isEmpty && edit.range == previous?.range { return nil }
            mergedUnits.append(contentsOf: baseUnits[cursor ..< edit.range.lowerBound])
            mergedUnits.append(contentsOf: edit.replacement)
            cursor = edit.range.upperBound
            previous = edit
        }
        mergedUnits.append(contentsOf: baseUnits[cursor...])
        return String(decoding: mergedUnits, as: UTF16.self)
    }
}

private extension ExactSourceText {
    struct SourceEdit: Equatable {
        let range: Range<Int>
        let replacement: [UInt16]
    }

    static func coveringWholeSurrogatePairs(_ edit: SourceEdit, in base: [UInt16]) -> SourceEdit {
        func splitsPair(at offset: Int) -> Bool {
            offset > 0 && offset < base.count &&
                UTF16.isLeadSurrogate(base[offset - 1]) && UTF16.isTrailSurrogate(base[offset])
        }

        var lowerBound = edit.range.lowerBound
        var upperBound = edit.range.upperBound
        var replacement = edit.replacement
        if splitsPair(at: lowerBound) {
            lowerBound -= 1
            replacement.insert(base[lowerBound], at: 0)
        }
        if splitsPair(at: upperBound) {
            replacement.append(base[upperBound])
            upperBound += 1
        }
        return SourceEdit(range: lowerBound ..< upperBound, replacement: replacement)
    }

    static func sourceEdits(from base: [UInt16], to target: [UInt16]) -> [SourceEdit]? {
        var prefix = 0
        let shorter = min(base.count, target.count)
        while prefix < shorter, base[prefix] == target[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < shorter - prefix, base[base.count - suffix - 1] == target[target.count - suffix - 1] {
            suffix += 1
        }
        let removed = base[prefix ..< base.count - suffix]
        let inserted = target[prefix ..< target.count - suffix]
        let (smaller, larger) = removed.count <= inserted.count ? (removed, inserted) : (inserted, removed)
        // After trimming, a nonempty gap on both sides cannot be a single insertion or deletion.
        let minimum = max(larger.count - smaller.count, smaller.isEmpty ? 0 : 2)
        let cellBudget = 4_000_000
        func fitsBudget(_ distance: Int) -> Bool {
            let context = min(prefix, distance) + min(suffix, distance)
            let width = min(inserted.count + context + 1, 2 * distance + 1)
            return removed.count + context + 1 <= cellBudget / width
        }
        guard minimum <= cellBudget, fitsBudget(minimum) else { return nil }
        if smaller.isEmpty || Set(smaller).isDisjoint(with: larger) {
            guard fitsBudget(removed.count + inserted.count) else { return nil }
            func occursInGap(_ unit: UInt16) -> Bool {
                removed.contains(unit) || inserted.contains(unit)
            }
            if prefix > 0, occursInGap(base[prefix - 1]) { return nil }
            if suffix > 0, occursInGap(base[removed.endIndex]) { return nil }
            return [SourceEdit(range: removed.indices, replacement: Array(inserted))]
        }

        let start = max(0, prefix - 1), tail = max(0, suffix - 1)
        var frontier = MatchFrontier(base: base[start ..< base.count - tail],
                                     target: target[start ..< target.count - tail])
        return frontier.uniqueEdits(while: fitsBudget)
    }

    struct MatchFrontier {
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
