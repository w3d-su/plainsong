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
        let currentEdits = currentUnitEdits.map { coveringWholeSurrogatePairs($0, in: baseUnits) }
        let proposedEdits = proposedUnitEdits.map { coveringWholeSurrogatePairs($0, in: baseUnits) }

        var mergedEdits = currentEdits
        for proposedEdit in proposedEdits {
            if mergedEdits.contains(proposedEdit) {
                continue
            }
            guard !mergedEdits.contains(where: { editsConflict($0, proposedEdit) }) else {
                return nil
            }
            mergedEdits.append(proposedEdit)
        }

        var mergedUnits = baseUnits
        for edit in mergedEdits.sorted(by: descendingSourceOrder) {
            mergedUnits.replaceSubrange(edit.range, with: edit.replacement)
        }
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

    static func editsConflict(_ lhs: SourceEdit, _ rhs: SourceEdit) -> Bool {
        if lhs.range.isEmpty, rhs.range.isEmpty {
            return lhs.range.lowerBound == rhs.range.lowerBound
        }
        if lhs.range.isEmpty {
            return rhs.range.lowerBound < lhs.range.lowerBound &&
                lhs.range.lowerBound < rhs.range.upperBound
        }
        if rhs.range.isEmpty {
            return lhs.range.lowerBound < rhs.range.lowerBound &&
                rhs.range.lowerBound < lhs.range.upperBound
        }
        return lhs.range.overlaps(rhs.range)
    }

    static func descendingSourceOrder(_ lhs: SourceEdit, _ rhs: SourceEdit) -> Bool {
        if lhs.range.lowerBound == rhs.range.lowerBound {
            return lhs.range.upperBound > rhs.range.upperBound
        }
        return lhs.range.lowerBound > rhs.range.lowerBound
    }
}

private extension ExactSourceText {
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
        let minimum = abs(removed.count - inserted.count)
        let cellBudget = 4_000_000
        func fitsBudget(_ distance: Int) -> Bool {
            let context = min(prefix, distance) + min(suffix, distance)
            let width = min(inserted.count + context + 1, 2 * distance + 1)
            return removed.count + context + 1 <= cellBudget / width
        }
        guard minimum <= cellBudget, fitsBudget(minimum) else { return nil }
        if removed.isEmpty || inserted.isEmpty {
            return singleGapEdit(removing: removed, inserting: inserted, in: base)
        }

        var maximum = min(cellBudget, removed.count + inserted.count)
        if !fitsBudget(maximum) {
            var lower = minimum
            while maximum - lower > 1 {
                let middle = lower + (maximum - lower) / 2
                if fitsBudget(middle) { lower = middle } else { maximum = middle }
            }
            maximum = lower
        }
        var distance = max(1, minimum)
        while distance <= maximum {
            let start = prefix - min(prefix, distance)
            let tail = suffix - min(suffix, distance)
            let band = EditDistances(base: base[start ..< base.count - tail],
                                     target: target[start ..< target.count - tail], limit: distance)
            if band.cost(band.base.count, band.target.count) <= distance {
                let first = band.edits(removingFirst: true)
                return first == band.edits(removingFirst: false) ? first : nil
            }
            if distance == maximum { break }
            distance = min(maximum, distance * 2)
        }
        return nil
    }

    static func singleGapEdit(removing removed: ArraySlice<UInt16>, inserting inserted: ArraySlice<UInt16>,
                              in base: [UInt16]) -> [SourceEdit]?
    {
        let gap = removed.isEmpty ? inserted : removed
        if removed.startIndex > 0, gap.contains(base[removed.startIndex - 1]) { return nil }
        if removed.endIndex < base.count, gap.contains(base[removed.endIndex]) { return nil }
        return [SourceEdit(range: removed.startIndex ..< removed.endIndex, replacement: Array(inserted))]
    }

    struct EditDistances {
        let base: ArraySlice<UInt16>
        let target: ArraySlice<UInt16>
        let limit: Int
        let width: Int
        private var costs: [Int32]

        init(base: ArraySlice<UInt16>, target: ArraySlice<UInt16>, limit: Int) {
            self.base = base
            self.target = target
            self.limit = limit
            width = min(target.count + 1, limit * 2 + 1)
            costs = Array(repeating: 0, count: (base.count + 1) * width)
            for row in 0 ... base.count {
                let start = max(0, row - limit)
                for column in start ... min(target.count, row + limit) {
                    let value: Int = if row == 0 || column == 0 {
                        row + column
                    } else if base[base.startIndex + row - 1] == target[target.startIndex + column - 1] {
                        cost(row - 1, column - 1)
                    } else {
                        min(cost(row - 1, column), cost(row, column - 1)) + 1
                    }
                    costs[row * width + column - start] = Int32(value)
                }
            }
        }

        func cost(_ row: Int, _ column: Int) -> Int {
            guard abs(row - column) <= limit else { return limit + 1 }
            return Int(costs[row * width + column - max(0, row - limit)])
        }

        func edits(removingFirst: Bool) -> [SourceEdit] {
            var row = base.count, column = target.count
            var endRow = row, endColumn = column
            var edits: [SourceEdit] = []
            func finishEdit() {
                if row < endRow || column < endColumn {
                    let removed = (base.startIndex + row) ..< (base.startIndex + endRow)
                    let inserted = (target.startIndex + column) ..< (target.startIndex + endColumn)
                    edits.append(SourceEdit(range: removed, replacement: Array(target[inserted])))
                }
            }
            while row > 0 || column > 0 {
                let distance = cost(row, column)
                let remove = row > 0 && cost(row - 1, column) + 1 == distance
                let insert = column > 0 && cost(row, column - 1) + 1 == distance
                if removingFirst, remove {
                    row -= 1
                } else if !removingFirst, insert {
                    column -= 1
                } else if row > 0, column > 0,
                          base[base.startIndex + row - 1] == target[target.startIndex + column - 1],
                          cost(row - 1, column - 1) == distance
                {
                    finishEdit()
                    row -= 1
                    column -= 1
                    endRow = row
                    endColumn = column
                } else if remove {
                    row -= 1
                } else {
                    column -= 1
                }
            }
            finishEdit()
            return edits.reversed()
        }
    }
}
