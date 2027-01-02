internal import SourceTextBuffers
import Foundation

/// One-based source lines (`\n` only) backed by chunked blocks (~256 lines/block) with
/// per-block base offsets for O(√L) incremental typing and `memchr` ASCII initialization.
public struct SourceLineIndex: Equatable {
    /// Edits larger than this are cheaper to drop and rebuild in bulk than to scan
    /// through `String.UTF16View`.
    public static let incrementalReplacementLimit = 65536
    private static let targetBlockSize = 256

    private struct Block: Equatable {
        var baseOffset: Int
        var relativeStarts: [Int]
    }

    private struct LinePosition {
        let block: Int
        let local: Int
        let globalIndex: Int
    }

    private var blocks: [Block]
    /// Source lines, counting the empty line after a final newline.
    public private(set) var lineCount: Int, textUTF16Count: Int

    /// Incremental edits can split a block at a different position from a fresh scan.
    /// The line mapping and document length define the index independently of those
    /// internal block boundaries.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.textUTF16Count == rhs.textUTF16Count, lhs.lineCount == rhs.lineCount else { return false }
        return lhs.blocks == rhs.blocks || lhs.absoluteStarts.elementsEqual(rhs.absoluteStarts)
    }

    private var absoluteStarts: some Sequence<Int> {
        blocks.lazy.flatMap { block in block.relativeStarts.lazy.map { block.baseOffset + $0 } }
    }

    public var lineStarts: [Int] {
        blocks.flatMap { block in block.relativeStarts.map { block.baseOffset + $0 } }
    }

    public init(text: String) {
        if let asciiStarts = text.utf8.withContiguousStorageIfAvailable({ bytes -> [Int]? in
            guard plainsong_is_ascii(bytes.baseAddress, bytes.count) else { return nil }
            var starts = [0]
            withUnsafeTemporaryAllocation(of: Int.self, capacity: min(16384, max(bytes.count, 1))) { found in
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
            self.init(flatStarts: asciiStarts, utf16Count: text.utf8.count)
            return
        }
        self.init(utf16: text as NSString)
    }

    public init(utf16 text: NSString) {
        let length = text.length, capacity = min(16384, max(length, 1))
        var starts = [0]
        withUnsafeTemporaryAllocation(of: Int.self, capacity: capacity) { found in
            withUnsafeTemporaryAllocation(of: unichar.self, capacity: capacity) { buffer in
                var loc = 0
                while loc < length {
                    let count = min(buffer.count, length - loc)
                    text.getCharacters(buffer.baseAddress!, range: NSRange(loc, count))
                    let lines = plainsong_line_starts(buffer.baseAddress!, count, loc, found.baseAddress!)
                    starts.append(contentsOf: UnsafeBufferPointer(start: found.baseAddress, count: lines))
                    loc += count
                }
            }
        }
        self.init(flatStarts: starts, utf16Count: length)
    }

    private init(flatStarts: [Int], utf16Count: Int) {
        textUTF16Count = utf16Count
        lineCount = flatStarts.count
        blocks = Self.chunkedBlocks(from: flatStarts)
    }

    public func oneBasedLine(containingUTF16Offset offset: Int) -> Int {
        max(1, firstLineStart(after: min(max(offset, 0), textUTF16Count)).globalIndex)
    }

    public func utf16Offset(forOneBasedLine line: Int) -> Int {
        guard line > 1 else { return 0 }
        var remaining = line - 1
        guard remaining < lineCount else { return textUTF16Count }
        for block in blocks {
            if remaining < block.relativeStarts.count { return block.baseOffset + block.relativeStarts[remaining] }
            remaining -= block.relativeStarts.count
        }
        return textUTF16Count
    }

    /// Applies one native text replacement, `range` in pre-edit UTF-16 offsets.
    /// Returns `false`, leaving the index unchanged, when the edit cannot be applied
    /// incrementally; the caller then rebuilds from the text.
    public mutating func replaceCharacters(in range: NSRange, with replacement: String) -> Bool {
        guard range.fits(inUTF16Length: textUTF16Count),
              replacement.utf8.count <= Self.incrementalReplacementLimit else { return false }
        var inserted: [Int] = [], repLen = 0
        for unit in replacement.utf16 {
            repLen += 1
            if unit == 10 { inserted.append(range.location + repLen) }
        }
        let first = firstLineStart(after: range.location), kept = firstLineStart(after: NSMaxRange(range))
        let delta = repLen - range.length, removedCount = kept.globalIndex - first.globalIndex
        if removedCount == 0, inserted.isEmpty {
            if delta != 0, first.block < blocks.count {
                if first.local > 0 {
                    for idx in first.local ..< blocks[first.block].relativeStarts.count {
                        blocks[first.block].relativeStarts[idx] += delta
                    }
                }
                for idx in (first.local == 0 ? first.block : first.block + 1) ..< blocks.count {
                    blocks[idx].baseOffset += delta
                }
            }
            textUTF16Count += delta
            return true
        }
        let startBlk = min(first.block, blocks.count - 1), endBlk = min(kept.block, blocks.count - 1)
        let localStart = first.block < blocks.count ? first.local : blocks[startBlk].relativeStarts.count
        let localEnd = kept.block < blocks.count ? kept.local : blocks[endBlk].relativeStarts.count
        let head = blocks[startBlk].relativeStarts[..<localStart].map { blocks[startBlk].baseOffset + $0 }
        let tail = blocks[endBlk].relativeStarts[localEnd...].map { blocks[endBlk].baseOffset + $0 + delta }
        let replacementBlocks = Self.chunkedBlocks(from: head + inserted + tail)
        blocks.replaceSubrange(startBlk ... endBlk, with: replacementBlocks)
        if delta !=
            0
        { for idx in (startBlk + replacementBlocks.count) ..< blocks.count {
            blocks[idx].baseOffset += delta
        } }
        lineCount += inserted.count - removedCount
        textUTF16Count += delta
        return true
    }

    private static func chunkedBlocks(from starts: [Int]) -> [Block] {
        var result: [Block] = [], pos = 0
        result.reserveCapacity((starts.count + targetBlockSize - 1) / targetBlockSize)
        while pos < starts.count {
            let end = min(pos + targetBlockSize, starts.count), base = starts[pos]
            result.append(Block(baseOffset: base, relativeStarts: starts[pos ..< end].map { $0 - base }))
            pos = end
        }
        return result
    }

    /// Index of the first line start greater than `offset`.
    private func firstLineStart(after offset: Int) -> LinePosition {
        let blockIdx = blocks.lowerBound { $0.baseOffset + $0.relativeStarts[$0.relativeStarts.count - 1] > offset }
        guard blockIdx < blocks.count
        else { return LinePosition(block: blocks.count, local: 0, globalIndex: lineCount) }
        let globalBefore = blocks[..<blockIdx].reduce(0) { $0 + $1.relativeStarts.count }
        let targetRel = offset - blocks[blockIdx].baseOffset
        let local = blocks[blockIdx].relativeStarts.lowerBound { $0 > targetRel }
        return LinePosition(block: blockIdx, local: local, globalIndex: globalBefore + local)
    }
}
