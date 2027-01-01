internal import SourceTextBuffers
import Foundation

/// One-based source lines (`\n` only) backed by `UInt32` relative-offset blocks (~1024 lines/block).
public struct SourceLineIndex: Equatable {
    public static let incrementalReplacementLimit = 65536
    private static let targetBlockSize = 1024

    private struct Block: Equatable { var baseOffset: Int; var relativeStarts: [UInt32] }
    private struct LinePosition { let block, local, globalIndex: Int }

    private var blocks: [Block]
    public private(set) var lineCount: Int, textUTF16Count: Int

    public static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.textUTF16Count == rhs.textUTF16Count, lhs.lineCount == rhs.lineCount else { return false }
        return lhs.blocks == rhs.blocks || lhs.absoluteStarts.elementsEqual(rhs.absoluteStarts)
    }

    private var absoluteStarts: some Sequence<Int> {
        blocks.lazy.flatMap { blk in blk.relativeStarts.lazy.map { blk.baseOffset + Int($0) } }
    }

    public var lineStarts: [Int] {
        Array(absoluteStarts)
    }

    public init(text: String) {
        if let built = text.utf8.withContiguousStorageIfAvailable({ bytes -> ([Block], Int)? in
            guard plainsong_is_ascii(bytes.baseAddress, bytes.count) else { return nil }
            var builder = BlockBuilder()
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
                    builder.append(UnsafeBufferPointer(start: found.baseAddress, count: lines)); offset += count
                }
            }
            return builder.finish()
        }) ?? nil {
            self.init(blocks: built.0, lineCount: built.1, textUTF16Count: text.utf8.count); return
        }
        self.init(utf16: text as NSString)
    }

    private init(blocks: [Block], lineCount: Int, textUTF16Count: Int) {
        (self.blocks, self.lineCount, self.textUTF16Count) = (blocks, lineCount, textUTF16Count)
    }

    public init(utf16 text: NSString) {
        let length = text.length, capacity = min(16384, max(length, 1))
        var builder = BlockBuilder()
        withUnsafeTemporaryAllocation(of: Int.self, capacity: capacity) { found in
            withUnsafeTemporaryAllocation(of: unichar.self, capacity: capacity) { buffer in
                var loc = 0
                while loc < length {
                    let count = min(buffer.count, length - loc)
                    text.getCharacters(buffer.baseAddress!, range: NSRange(loc, count))
                    let lines = plainsong_line_starts(buffer.baseAddress!, count, loc, found.baseAddress!)
                    builder.append(UnsafeBufferPointer(start: found.baseAddress, count: lines)); loc += count
                }
            }
        }
        let built = builder.finish(); (blocks, lineCount, textUTF16Count) = (built.0, built.1, length)
    }

    public func oneBasedLine(containingUTF16Offset offset: Int) -> Int {
        max(1, firstLineStart(after: min(max(offset, 0), textUTF16Count)).globalIndex)
    }

    public func utf16Offset(forOneBasedLine line: Int) -> Int {
        guard line > 1 else { return 0 }
        var remaining = line - 1; guard remaining < lineCount else { return textUTF16Count }
        for block in blocks {
            if remaining < block.relativeStarts.count { return block.baseOffset + Int(block.relativeStarts[remaining]) }
            remaining -= block.relativeStarts.count
        }
        return textUTF16Count
    }

    public mutating func replaceCharacters(in range: NSRange, with replacement: String) -> Bool {
        guard range.fits(inUTF16Length: textUTF16Count),
              replacement.utf8.count <= Self.incrementalReplacementLimit else { return false }
        var inserted: [Int] = [], repLen = 0
        for unit in replacement.utf16 {
            repLen += 1; if unit == 10 { inserted.append(range.location + repLen) }
        }
        let first = firstLineStart(after: range.location), kept = firstLineStart(after: NSMaxRange(range))
        let delta = repLen - range.length, removedCount = kept.globalIndex - first.globalIndex
        if removedCount == 0, inserted.isEmpty, shiftInPlaceIfPossible(from: first, delta: delta) { return true }
        let startBlk = min(first.block, blocks.count - 1), endBlk = min(kept.block, blocks.count - 1)
        let localStart = first.block < blocks.count ? first.local : blocks[startBlk].relativeStarts.count
        let localEnd = kept.block < blocks.count ? kept.local : blocks[endBlk].relativeStarts.count
        let head = blocks[startBlk].relativeStarts[..<localStart].map { blocks[startBlk].baseOffset + Int($0) }
        let tail = blocks[endBlk].relativeStarts[localEnd...].map { blocks[endBlk].baseOffset + Int($0) + delta }
        let rep = Self.chunkedBlocks(from: head + inserted + tail)
        blocks.replaceSubrange(startBlk ... endBlk, with: rep)
        if delta != 0 { for idx in (startBlk + rep.count) ..< blocks.count {
            blocks[idx].baseOffset += delta
        } }
        lineCount += inserted.count - removedCount; textUTF16Count += delta; return true
    }

    private mutating func shiftInPlaceIfPossible(from first: LinePosition, delta: Int) -> Bool {
        guard delta != 0, first.block < blocks.count else { textUTF16Count += delta; return true }
        if first.local > 0 {
            guard (0 ... Int(UInt32.max)).contains(Int(blocks[first.block].relativeStarts.last ?? 0) + delta)
            else { return false }
            for idx in first.local ..< blocks[first.block].relativeStarts.count {
                blocks[first.block].relativeStarts[idx] = UInt32(Int(blocks[first.block].relativeStarts[idx]) + delta)
            }
        }
        for idx in (first.local == 0 ? first.block : first.block + 1) ..< blocks.count {
            blocks[idx].baseOffset += delta
        }
        textUTF16Count += delta; return true
    }

    private struct BlockBuilder {
        private var blocks: [Block] = [], curBase = 0, curRel: [UInt32] = [], count = 0
        init(seeded: Bool = true) {
            if seeded { curRel = [0]; count = 1 }
        }

        mutating func append(_ starts: some Sequence<Int>) {
            for start in starts {
                if curRel.isEmpty || curRel.count >= SourceLineIndex.targetBlockSize
                    || start - curBase > Int(UInt32.max)
                {
                    if !curRel.isEmpty { blocks.append(Block(baseOffset: curBase, relativeStarts: curRel)) }
                    curBase = start; curRel = []; curRel.reserveCapacity(SourceLineIndex.targetBlockSize); curRel
                        .append(0)
                } else { curRel.append(UInt32(start - curBase)) }
                count += 1
            }
        }

        mutating func finish() -> ([Block], Int) {
            if !curRel.isEmpty { blocks.append(Block(baseOffset: curBase, relativeStarts: curRel)) }
            return (blocks, count)
        }
    }

    private static func chunkedBlocks(from starts: [Int]) -> [Block] {
        var builder = BlockBuilder(seeded: false); builder.append(starts); return builder.finish().0
    }

    private func firstLineStart(after offset: Int) -> LinePosition {
        let blockIdx = blocks.lowerBound { $0.baseOffset + Int($0.relativeStarts.last ?? 0) > offset }
        guard blockIdx < blocks.count
        else { return LinePosition(block: blocks.count, local: 0, globalIndex: lineCount) }
        let globalBefore = blocks[..<blockIdx].reduce(0) { $0 + $1.relativeStarts.count }
        let local = blocks[blockIdx].relativeStarts.lowerBound { Int($0) > offset - blocks[blockIdx].baseOffset }
        return LinePosition(block: blockIdx, local: local, globalIndex: globalBefore + local)
    }
}
