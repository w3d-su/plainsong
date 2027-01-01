import Foundation
import MarkdownCore

/// Finds a line above the viewport where a parse can begin and still read the viewport as a parse
/// of the whole document would. Without it a nested list item turns into indented code, and
/// emphasis opened on the line above is lost, as soon as the lines they depend on scroll away.
/// The lines in between are parsed as blocks. Only the last `maximumInlineContext` units of them
/// get an inline parse, and only in the paragraph the viewport cuts into.
enum MarkdownBlockStart {
    /// How far up the search goes. Past it the viewport is parsed from its own first line, so one
    /// endless list cannot make every keystroke parse the whole document.
    static let maximumContext = 16384
    static let maximumInlineContext = 512

    /// Where to begin parsing for `range`, which starts a line and holds its own fences whole.
    static func context(of range: NSRange, in source: String) -> Int {
        guard range.location > 0 else { return 0 }
        let nsSource = source as NSString, window = Window(nsSource, above: range.location), floor = window.floor
        var blocks = MarkdownFenceScanner
            .closedBlocks(in: source, within: NSRange(floor, range.location - floor))
        var start = range.location, isInText = true
        while start > 0, !window.isRootBlock(at: start) {
            if let block = blocks.last, NSMaxRange(block) == start {
                // Nothing above an unindented fence or the frontmatter reaches below it. An indented
                // fence can belong to a list, so the search goes on from its opening line.
                blocks.removeLast()
                if ![9, 32].contains(nsSource.character(at: block.location)) { return start }
                guard block.location >= floor else { return range.location }
                start = block.location
                isInText = false
            } else {
                guard let above = window.lineStart(above: start) else { return range.location }
                if window.endsHTMLBlock(at: above) { return start }
                start = above
                // Text without blank lines is one paragraph, which the parser reads anew at every
                // keystroke. Any of its lines will do as a beginning.
                isInText = isInText && window.isText(at: start)
                if isInText, range.location - start > maximumInlineContext { return start }
            }
        }
        return start
    }

    /// The text that the search may read, at document offsets.
    private struct Window {
        let floor: Int
        private let units: [UInt16]

        init(_ source: NSString, above lineStart: Int) {
            floor = max(0, lineStart - maximumContext)
            // A few units of the line itself are enough to read its marker.
            let range = NSRange(floor, min(source.length, lineStart + 64) - floor)
            var units = [UInt16](repeating: 0, count: range.length)
            source.getCharacters(&units, range: range)
            self.units = units
        }

        /// The start of the line that ends right before `lineStart`, or `nil` when it lies above the window.
        func lineStart(above lineStart: Int) -> Int? {
            var idx = lineStart - floor - 1
            guard idx >= 0 else { return nil }
            if units[idx] == 10, idx > 0, units[idx - 1] == 13 { idx -= 1 }
            while idx > 0, !isTerminator(units[idx - 1]) {
                idx -= 1
            }
            return idx > 0 || floor == 0 ? floor + idx : nil
        }

        /// Whether the line at `lineStart` opens a block at the top level whatever stands above it: an
        /// unindented line after a blank one, a heading, a bullet with text or a fence.
        func isRootBlock(at lineStart: Int) -> Bool {
            let start = lineStart - floor
            guard start < units.count, !isTerminator(units[start]), !isBlank(units[start]) else { return false }
            if let above = self.lineStart(above: lineStart),
               isTerminator(units[(above - floor)...].first { !isBlank($0) } ?? 10) { return true }
            var end = start
            while end < units.count, units[end] == units[start] {
                end += 1
            }
            switch units[start] {
            case 0x23: return end - start <= 6 &&
                (end == units.count || isBlank(units[end]) || isTerminator(units[end]))
            case 0x7E: return end - start >= 3
            case 0x60: return end - start >= 3 && !units[end...].prefix { !isTerminator($0) }.contains(0x60)
            case 0x2A, 0x2B, 0x2D:
                guard end == start + 1, end < units.count, isBlank(units[end]) else { return false }
                return units[end...].first { !isBlank($0) }.map { !isTerminator($0) } ?? false
            default: return false
            }
        }

        /// Whether the line is text that reads the same at the start of a paragraph and further down in it.
        /// False for anything that could be a marker, a table row, a tag or an MDX import.
        func isText(at lineStart: Int) -> Bool {
            let line = units[(lineStart - floor)...].prefix { !isTerminator($0) }
            let text = line.drop { $0 == 0x2A || $0 == 0x5F || $0 == 0x60 }
            guard let first = text.first, text.startIndex - line.startIndex < 3,
                  !line.contains(0x7C) else { return false }
            switch first {
            case 0x30 ... 0x39: return ![0x2E, 0x29].contains(text.first { !(0x30 ... 0x39 ~= $0) })
            case 0x22, 0x27, 0x28, 0x41 ... 0x5A, 0x61 ... 0x7A, 0x80...: break
            default: return false
            }
            return !["import ", "export "].contains(String(decoding: line.prefix(7), as: UTF16.self))
        }

        /// Whether the line closes a comment, `<pre>`, `<script>`, `<style>` or `<textarea>`, which can
        /// hold blank lines. The next line starts a new block.
        func endsHTMLBlock(at lineStart: Int) -> Bool {
            let start = lineStart - floor
            guard units[start] == 0x3C || units[start] == 0x2D else { return false }
            let text = String(decoding: units[start...].prefix(10), as: UTF16.self).lowercased()
            return ["-->", "</pre>", "</script>", "</style>", "</textarea"].contains { text.hasPrefix($0) }
        }

        private func isBlank(_ unit: UInt16) -> Bool {
            unit == 32 || unit == 9
        }

        private func isTerminator(_ unit: UInt16) -> Bool {
            unit == 10 || unit == 13
        }
    }
}
