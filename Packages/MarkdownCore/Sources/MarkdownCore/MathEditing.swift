import Foundation

private typealias Edit = MarkdownTextEditingSupport

enum MathInsertionVerdict: Equatable { case allowed, refused, existingFormula(inner: NSRange) }

/// Pure logic for Format ▸ Insert Inline Math / Insert Display Math.
enum MathEditing {
    static func insertInlineMath(in text: String, selection: NSRange, fileKind: FileKind) -> MarkdownEditResult? {
        let storage = text as NSString, sel = Edit.clamped(selection, to: text)
        switch MathInsertionContext.evaluate(
            in: text,
            storage: storage,
            selection: sel,
            fileKind: fileKind,
            display: false
        ) {
        case .refused: return nil
        case let .existingFormula(inner): return MarkdownEditResult(NSRange(sel.location, 0), "", sel: inner)
        case .allowed: break
        }
        guard !touchesDollarOrEscape(sel, in: storage) else { return nil }
        guard sel.length > 0 else { return MarkdownEditResult(sel, "$x$", sel: NSRange(sel.location + 1, 1)) }
        let selected = storage.substring(with: sel)
        guard !selected.contains("\n"), !selected.contains("\r"), !selected.contains("$"),
              !isEscaped(at: NSMaxRange(sel), in: storage) else { return nil }
        return MarkdownEditResult(sel, "$\(selected)$", sel: NSRange(sel.location + 1, sel.length))
    }

    static func insertDisplayMath(in text: String, selection: NSRange, fileKind: FileKind) -> MarkdownEditResult? {
        let storage = text as NSString, sel = Edit.clamped(selection, to: text)
        switch MathInsertionContext.evaluate(
            in: text,
            storage: storage,
            selection: sel,
            fileKind: fileKind,
            display: true
        ) {
        case .refused: return nil
        case let .existingFormula(inner): return MarkdownEditResult(NSRange(sel.location, 0), "", sel: inner)
        case .allowed: break
        }
        let selected = storage.substring(with: sel)
        guard !selected.contains("$$") else { return nil }
        var range = sel
        if sel.length == 0 {
            let line = Edit.line(containing: sel.location, in: storage)
            if Edit.isBlank(line.text) { range = line.range }
        }
        let trimmed = selected.trimmingCharacters(in: .newlines), inner = trimmed.isEmpty ? "x" : trimmed
        let pad: (Int, Bool) -> String = { cnt, need in !need ? "" : (cnt == 0 ? "\n\n" : (cnt == 1 ? "\n" : "")) }
        let prefix = pad(lineBreaks(from: range.location, in: storage, back: true), range.location > 0)
        let suffix = pad(
            lineBreaks(from: NSMaxRange(range), in: storage, back: false),
            NSMaxRange(range) < storage.length
        )
        return MarkdownEditResult(
            range, "\(prefix)$$\n\(inner)\n$$\(suffix)",
            sel: NSRange(range.location + (prefix as NSString).length + 3, (inner as NSString).length)
        )
    }

    private static func touchesDollarOrEscape(_ range: NSRange, in storage: NSString) -> Bool {
        let end = NSMaxRange(range)
        if end < storage.length, storage.character(at: end) == 0x24 { return true }
        guard range.location > 0 else { return false }
        return storage.character(at: range.location - 1) == 0x24
            ? !isEscaped(at: range.location - 1, in: storage) : isEscaped(at: range.location, in: storage)
    }

    private static func isEscaped(at loc: Int, in storage: NSString) -> Bool {
        var count = 0, idx = loc
        while idx > 0, storage.character(at: idx - 1) == 0x5C {
            count += 1; idx -= 1
        }
        return count % 2 == 1
    }

    private static func lineBreaks(from loc: Int, in storage: NSString, back: Bool) -> Int {
        var count = 0, idx = loc
        while back ? idx > 0 : idx < storage.length {
            let unit = storage.character(at: back ? idx - 1 : idx)
            guard unit == 10 || unit == 13 else { break }
            let pair = back ? (unit == 10 && idx >= 2 && storage.character(at: idx - 2) == 13)
                : (unit == 13 && idx + 1 < storage.length && storage.character(at: idx + 1) == 10)
            idx += (back ? -1 : 1) * (pair ? 2 : 1)
            count += 1
        }
        return count
    }
}

/// Conservative line-level context guard for inline/display math insertion.
enum MathInsertionContext {
    private enum RegionKind { case fence(marker: unichar, length: Int), dollarBlock }
    private struct OpenRegion { let kind: RegionKind; let isFormula: Bool; let start: Int; let innerStart: Int }

    static func evaluate(
        in text: String, storage: NSString? = nil, selection: NSRange, fileKind: FileKind, display: Bool
    ) -> MathInsertionVerdict {
        let storage = storage ?? (text as NSString), sel = Edit.clamped(selection, to: text)
        if let verdict = blockVerdict(in: text, storage: storage, start: sel.location, end: NSMaxRange(sel)) {
            return verdict
        }
        let lines = Edit.lines(overlapping: sel, in: storage)
        if fileKind == .mdx, lines.contains(where: { $0.text.hasPrefix("import ") || $0.text.hasPrefix("export ") }) {
            return .refused
        }
        for line in lines {
            if let verdict = inlineVerdict(in: line, selection: sel) { return verdict }
        }
        return display && !allowsDisplayMath(on: lines) ? .refused : .allowed
    }

    private static func blockVerdict(in text: String, storage: NSString, start: Int,
                                     end: Int) -> MathInsertionVerdict?
    {
        var next: MarkdownLine? = Edit.line(containing: 0, in: storage)
        if let fm = MarkdownFenceScanner.frontmatter(in: text) {
            let closing = Edit.line(containing: NSMaxRange(fm.contentRange), in: storage)
            if start <= closing.endLocation { return .refused }
            next = closing.fullEndLocation > closing.endLocation ? Edit.line(
                containing: closing.fullEndLocation,
                in: storage
            ) : nil
        }
        var openRegion: OpenRegion?, prevContentEnd = 0
        while let line = next {
            if let region = openRegion {
                if closes(region, line: line) {
                    let outer = NSRange(region.start, line.endLocation - region.start)
                    if start <= NSMaxRange(outer), end >= outer.location {
                        let inner = NSRange(region.innerStart, max(0, prevContentEnd - region.innerStart))
                        return start >= outer.location && end <= NSMaxRange(outer) && region.isFormula
                            ? .existingFormula(inner: inner) : .refused
                    }
                    openRegion = nil
                } else { prevContentEnd = line.endLocation }
            } else {
                if line.range.location > end { return nil }
                if let opened = opener(for: line) { openRegion = opened; prevContentEnd = line.fullEndLocation }
            }
            next = line.fullEndLocation > line.endLocation ? Edit
                .line(containing: line.fullEndLocation, in: storage) : nil
        }
        return openRegion.map { end >= $0.start } == true ? .refused : nil
    }

    private static func opener(for line: MarkdownLine) -> OpenRegion? {
        let units = Array(line.text.utf16), indent = units.prefix { $0 == 32 }.count
        guard indent <= 3, indent < units.count else { return nil }
        let marker = units[indent]
        if marker == 0x60 || marker == 0x7E {
            let run = units.runEnd(from: indent) - indent
            guard run >= 3 else { return nil }
            let info = String(decoding: units[(indent + run)...], as: UTF16.self).trimmingCharacters(in: .whitespaces)
            if marker == 0x60, info.contains("`") { return nil }
            let word = info.split(whereSeparator: { $0 == " " || $0 == "\t" }).first?.lowercased()
            return OpenRegion(
                kind: .fence(marker: marker, length: run), isFormula: word == "math",
                start: line.range.location, innerStart: line.fullEndLocation
            )
        }
        guard String(decoding: units[indent...], as: UTF16.self).trimmingCharacters(in: .whitespaces) == "$$"
        else { return nil }
        return OpenRegion(
            kind: .dollarBlock,
            isFormula: true,
            start: line.range.location,
            innerStart: line.fullEndLocation
        )
    }

    private static func closes(_ region: OpenRegion, line: MarkdownLine) -> Bool {
        let units = Array(line.text.utf16), indent = units.prefix { $0 == 32 }.count
        guard indent <= 3 else { return false }
        switch region.kind {
        case .dollarBlock: return String(decoding: units[indent...], as: UTF16.self)
            .trimmingCharacters(in: .whitespaces) == "$$"
        case let .fence(marker, length):
            guard indent < units.count, units[indent] == marker else { return false }
            let end = units.runEnd(from: indent)
            return end - indent >= length && units[end...].allSatisfy(\.isSpaceOrTab)
        }
    }

    private static func inlineVerdict(in line: MarkdownLine, selection: NSRange) -> MathInsertionVerdict? {
        let units = Array(line.text.utf16), base = line.range.location
        var idx = 0
        while idx < units.count {
            let unit = units[idx]
            if unit == 0x5C { idx += 2; continue }
            guard unit == 0x60 || unit == 0x24 else { idx += 1; continue }
            let run = units.runEnd(from: idx) - idx
            guard let close = closingRun(in: units, from: idx + run, length: run, of: unit), close > idx + run else {
                idx += run; continue
            }
            let outer = NSRange(base + idx, close + run - idx)
            let hits = selection.length > 0
                ? selection.location < NSMaxRange(outer) && NSMaxRange(selection) > outer.location
                : selection.location > outer.location && selection.location < NSMaxRange(outer)
            if hits {
                let inside = selection.location >= outer.location && NSMaxRange(selection) <= NSMaxRange(outer)
                return unit == 0x24 && inside ? .existingFormula(inner: NSRange(base + idx + run, close - idx - run)) :
                    .refused
            }
            idx = close + run
        }
        return nil
    }

    private static func closingRun(in units: [unichar], from start: Int, length: Int, of marker: unichar) -> Int? {
        var idx = start
        while idx < units.count {
            if marker == 0x24, units[idx] == 0x5C {
                idx += 2
            } else if units[idx] == marker {
                let run = units.runEnd(from: idx) - idx
                if run == length { return idx }
                idx += run
            } else { idx += 1 }
        }
        return nil
    }

    private static func allowsDisplayMath(on lines: [MarkdownLine]) -> Bool {
        var sawContent = false, sawGap = false
        for line in lines {
            if Edit.isBlank(line.text) { if sawContent { sawGap = true }; continue }
            if sawGap || startsBlockConstruct(line.text) { return false }
            sawContent = true
        }
        return true
    }

    private static func startsBlockConstruct(_ line: String) -> Bool {
        let units = Array(line.utf16), indent = units.prefix { $0 == 32 }.count
        guard indent <= 3, indent < units.count else { return false }
        let first = units[indent]
        if [0x3E, 0x23, 0x7C].contains(first) { return true }
        if [0x2D, 0x2A, 0x2B].contains(first) { return indent + 1 < units.count && units[indent + 1].isSpaceOrTab }
        let after = units[indent...].firstIndex { !$0.isASCIIDigit } ?? units.count
        return (1 ... 9).contains(after - indent) && after + 1 < units.count
            && (units[after] == 0x2E || units[after] == 0x29) && units[after + 1].isSpaceOrTab
    }
}
