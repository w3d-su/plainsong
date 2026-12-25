internal import SourceTextBuffers
import Foundation

/// One-based source lines for scroll sync and the line-number gutter. Only `\n` starts a
/// line, matching the preview's `data-line` numbering.
///
/// Backed by chunked blocks (~256 lines per block) with per-block base offsets so typing
/// updates shift only local relative entries + block bases (`O(√L)` / ~`O(log L)`), and
/// native ASCII strings initialize via `memchr` without UTF-16 bridging.
public struct SourceLineIndex: Equatable {
    public static let incrementalReplacementLimit = 65536
    private static let targetBlockSize = 256

    private struct Block: Equatable {
        var baseOffset: Int
        /// Offsets relative to `baseOffset` (strictly non-decreasing; first block starts with 0).
        var relativeStarts: [Int]
    }

    private var blocks: [Block]
    public private(set) var lineCount: Int
    public private(set) var textUTF16Count: Int

    public var lineStarts: [Int] {
        var result: [Int] = []
        result.reserveCapacity(lineCount)
        for block in blocks {
            for rel in block.relativeStarts {
                result.append(block.baseOffset + rel)
            }
        }
        return result
    }

    public init(text: String) {
        if let asciiStarts = text.utf8.withContiguousStorageIfAvailable({ bytes -> [Int]? in
            guard plainsong_is_ascii(bytes.baseAddress, bytes.count) else { return nil }
            var starts = [0]
            let chunk = 16384
            withUnsafeTemporaryAllocation(of: Int.self, capacity: min(chunk, max(bytes.count, 1))) { found in
                var offset = 0
                while offset < bytes.count {
                    let count = min(found.count, bytes.count - offset)
                    let lines = plainsong_utf8_line_starts(
                        bytes.baseAddress! + offset,
                        count,
                        offset,
                        found.baseAddress!
                    )
                    starts.append(contentsOf: UnsafeBufferPointer(start: found.baseAddress, count: lines))
                    offset += count
                }
            }
            return starts
        }) ?? nil {
            self.init(flatStarts: asciiStarts, textUTF16Count: text.utf8.count)
            return
        }
        self.init(utf16: text as NSString)
    }

    public init(utf16 text: NSString) {
        let length = text.length
        let capacity = min(16384, max(length, 1))
        var starts = [0]
        withUnsafeTemporaryAllocation(of: Int.self, capacity: capacity) { found in
            withUnsafeTemporaryAllocation(of: unichar.self, capacity: capacity) { buffer in
                var location = 0
                while location < length {
                    let count = min(buffer.count, length - location)
                    let start = buffer.baseAddress!
                    text.getCharacters(start, range: NSRange(location: location, length: count))
                    let lines = plainsong_line_starts(start, count, location, found.baseAddress!)
                    starts.append(contentsOf: UnsafeBufferPointer(start: found.baseAddress, count: lines))
                    location += count
                }
            }
        }
        self.init(flatStarts: starts, textUTF16Count: length)
    }

    private init(flatStarts: [Int], textUTF16Count: Int) {
        self.textUTF16Count = textUTF16Count
        lineCount = flatStarts.count
        var built: [Block] = []
        built.reserveCapacity((flatStarts.count + Self.targetBlockSize - 1) / Self.targetBlockSize)
        var idx = 0
        while idx < flatStarts.count {
            let end = min(idx + Self.targetBlockSize, flatStarts.count)
            let base = flatStarts[idx]
            var rel: [Int] = []
            rel.reserveCapacity(end - idx)
            for pos in idx ..< end {
                rel.append(flatStarts[pos] - base)
            }
            built.append(Block(baseOffset: base, relativeStarts: rel))
            idx = end
        }
        blocks = built
    }

    public func oneBasedLine(containingUTF16Offset offset: Int) -> Int {
        let clamped = min(max(offset, 0), textUTF16Count)
        return max(1, firstLineStart(after: clamped).globalIndex)
    }

    public func utf16Offset(forOneBasedLine line: Int) -> Int {
        guard line > 1 else { return 0 }
        var remaining = line - 1
        guard remaining < lineCount else { return textUTF16Count }
        for block in blocks {
            if remaining < block.relativeStarts.count {
                return block.baseOffset + block.relativeStarts[remaining]
            }
            remaining -= block.relativeStarts.count
        }
        return textUTF16Count
    }

    public mutating func replaceCharacters(in range: NSRange, with replacement: String) -> Bool {
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0,
              range.location <= textUTF16Count - range.length,
              replacement.utf8.count <= Self.incrementalReplacementLimit
        else { return false }

        var inserted: [Int] = []
        var replacementLength = 0
        for unit in replacement.utf16 {
            replacementLength += 1
            if unit == 10 { inserted.append(range.location + replacementLength) }
        }

        let first = firstLineStart(after: range.location)
        let kept = firstLineStart(after: NSMaxRange(range))
        let delta = replacementLength - range.length
        let removedCount = kept.globalIndex - first.globalIndex

        // Fast path: no line starts added or removed (typical typing keystroke!).
        if removedCount == 0, inserted.isEmpty {
            if delta != 0 { shiftStarts(fromBlock: first.block, localIndex: first.local, by: delta) }
            textUTF16Count += delta
            return true
        }

        spliceBlocks(from: first, to: kept, inserted: inserted, delta: delta)
        lineCount += inserted.count - removedCount
        textUTF16Count += delta
        return true
    }

    private mutating func spliceBlocks(from first: LinePosition, to kept: LinePosition, inserted: [Int], delta: Int) {
        let startBlock = min(first.block, blocks.count - 1)
        let endBlock = min(kept.block, blocks.count - 1)
        let localStart = first.block < blocks.count ? first.local : blocks[startBlock].relativeStarts.count
        let localEnd = kept.block < blocks.count ? kept.local : blocks[endBlock].relativeStarts.count

        var combined: [Int] = []
        let firstBase = blocks[startBlock].baseOffset
        for idx in 0 ..< localStart {
            combined.append(firstBase + blocks[startBlock].relativeStarts[idx])
        }
        combined.append(contentsOf: inserted)
        let lastBase = blocks[endBlock].baseOffset
        for idx in localEnd ..< blocks[endBlock].relativeStarts.count {
            combined.append(lastBase + blocks[endBlock].relativeStarts[idx] + delta)
        }

        let replacementBlocks = Self.chunkedBlocks(from: combined)
        blocks.replaceSubrange(startBlock ... endBlock, with: replacementBlocks)
        if delta != 0 {
            let shiftStart = startBlock + replacementBlocks.count
            for idx in shiftStart ..< blocks.count {
                blocks[idx].baseOffset += delta
            }
        }
    }

    private static func chunkedBlocks(from starts: [Int]) -> [Block] {
        var result: [Block] = []
        result.reserveCapacity((starts.count + targetBlockSize - 1) / targetBlockSize)
        var pos = 0
        while pos < starts.count {
            let chunkEnd = min(pos + targetBlockSize, starts.count)
            let base = starts[pos]
            var rel: [Int] = []
            rel.reserveCapacity(chunkEnd - pos)
            for idx in pos ..< chunkEnd {
                rel.append(starts[idx] - base)
            }
            result.append(Block(baseOffset: base, relativeStarts: rel))
            pos = chunkEnd
        }
        return result
    }

    private mutating func shiftStarts(fromBlock blockIndex: Int, localIndex: Int, by delta: Int) {
        guard blockIndex < blocks.count else { return }
        if localIndex == 0 {
            for idx in blockIndex ..< blocks.count {
                blocks[idx].baseOffset += delta
            }
            return
        }
        for idx in localIndex ..< blocks[blockIndex].relativeStarts.count {
            blocks[blockIndex].relativeStarts[idx] += delta
        }
        for idx in (blockIndex + 1) ..< blocks.count {
            blocks[idx].baseOffset += delta
        }
    }

    private struct LinePosition { let block: Int; let local: Int; let globalIndex: Int }

    /// Position of the first line start strictly greater than `offset`.
    private func firstLineStart(after offset: Int) -> LinePosition {
        var low = 0
        var high = blocks.count
        while low < high {
            let mid = low + (high - low) / 2
            let block = blocks[mid]
            let lastStart = block.baseOffset + block.relativeStarts[block.relativeStarts.count - 1]
            if lastStart <= offset {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low < blocks.count else {
            return LinePosition(block: blocks.count, local: 0, globalIndex: lineCount)
        }
        var globalBefore = 0
        for idx in 0 ..< low {
            globalBefore += blocks[idx].relativeStarts.count
        }
        let block = blocks[low]
        let targetRel = offset - block.baseOffset
        var lo = 0
        var hi = block.relativeStarts.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if block.relativeStarts[mid] <= targetRel { lo = mid + 1 } else { hi = mid }
        }
        return LinePosition(block: low, local: lo, globalIndex: globalBefore + lo)
    }
}
