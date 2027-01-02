import AppKit
import CoreText
import MarkdownCore
import SyntaxKit

/// Measures columns and places tab stops for eligible WYSIWYG tables.
@MainActor
enum WYSIWYGTablePresentationPlanner {
    /// Space on each side of a cell's content, in points.
    static let cellPadding: CGFloat = 8
    struct Layout { let baseFont: NSFont, baseStyle: NSParagraphStyle, availableWidth: CGFloat, generation: UInt64 }

    /// Height of the collapsed delimiter row: half a text line, room for the header rule.
    static func collapsedRowHeight(for font: NSFont) -> CGFloat {
        ((font.ascender - font.descender + font.leading) / 2).rounded(.up)
    }

    static func markers(
        for region: WYSIWYGTableRegion, in text: NSAttributedString, layout: Layout
    ) -> [WYSIWYGTableRowPresentationMarker]? {
        guard region.isEligible, NSMaxRange(region.sourceRange) <= text.length else { return nil }
        let rows = region.rows, header = rows[0]
        let cellWidths: [[CGFloat]] = rows.enumerated().map { idx, row in
            idx == 1 ? [] : row.cells.map {
                presentedWidth(of: $0.contentRange, in: text, baseFont: layout.baseFont, isHeader: idx == 0)
            }
        }
        var widths = [CGFloat](repeating: layout.baseFont.pointSize, count: header.cells.count)
        for row in cellWidths {
            for (col, wid) in row.enumerated() {
                widths[col] = max(widths[col], wid)
            }
        }
        var lefts: [CGFloat] = [], cursor: CGFloat = 0
        for col in widths.indices {
            lefts.append(cursor + (col == 0 && !header.hasLeadingPipe ? 0 : cellPadding))
            cursor = lefts[col] + widths[col] + cellPadding
        }
        guard cursor <= layout.availableWidth else { return nil }
        let aligns = rows[1].cells.map(\.alignment)
        let collapsed = layout.baseStyle.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
        let colH = collapsedRowHeight(for: layout.baseFont)
        collapsed.tabStops = []
        collapsed.minimumLineHeight = colH
        collapsed.maximumLineHeight = colH
        collapsed.lineHeightMultiple = 0
        collapsed.paragraphSpacing = 0
        collapsed.paragraphSpacingBefore = 0
        return rows.enumerated().map { idx, row in
            let kind: WYSIWYGTableRowPresentationMarker.Kind = idx == 0 ? .header : (idx == 1 ? .delimiter : .body)
            let isDelim = kind == .delimiter
            let style: NSParagraphStyle
            if isDelim {
                style = collapsed
            } else {
                let para = layout.baseStyle.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                para.tabStops = cellWidths[idx].enumerated().compactMap { col, wid in
                    guard col > 0 || header.hasLeadingPipe else { return nil }
                    let slack = max(0, widths[col] - wid)
                    let off: CGFloat = aligns[col] == .center ? slack / 2 : (aligns[col] == .right ? slack : 0)
                    return NSTextTab(textAlignment: .left, location: lefts[col] + off)
                }
                style = para
            }
            return WYSIWYGTableRowPresentationMarker(
                generation: layout.generation, rowRange: row.lineRange, kind: kind,
                contentRanges: isDelim ? [] : row.cells.map(\.contentRange),
                tabOffsets: isDelim ? [] : row.cells.compactMap {
                    let pos = $0.rawRange.location - 1
                    return pos >= row.lineRange.location ? pos : nil
                }, paragraphStyle: style
            )
        }
    }

    /// Width of a cell's content as the projection lays it out: folded inline delimiters are
    /// zero width and header cells are bold.
    private static func presentedWidth(
        of range: NSRange, in text: NSAttributedString, baseFont: NSFont, isHeader: Bool
    ) -> CGFloat {
        guard range.length > 0, NSMaxRange(range) <= text.length,
              let content = text.attributedSubstring(from: range).mutableCopy() as? NSMutableAttributedString
        else { return 0 }
        let whole = NSRange(0, content.length)
        var fontless: [NSRange] = [], folded: [NSRange] = []
        content.enumerateAttributes(in: whole) { attrs, run, _ in
            if attrs[.font] == nil { fontless.append(run) }
            if WYSIWYGInlineFoldPresentation.containsFoldedDelimiterAttributes(attrs) { folded.append(run) }
        }
        fontless.forEach { content.addAttribute(.font, value: baseFont, range: $0) }
        for item in folded {
            content.mutableString.replaceCharacters(in: item, with: String(repeating: "\u{200B}", count: item.length))
        }
        if isHeader { WYSIWYGTableRowPresentationMarker.embolden(content, in: whole) }
        return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(content), nil, nil, nil))
    }
}

/// Attribute carried by raw backing ranges of a presented table row.
final class WYSIWYGTableRowPresentationMarker: NSObject {
    static let attribute = NSAttributedString.Key("app.plainsong.wysiwyg.tableRowPresentation")
    /// Set on the projected paragraph of a collapsed delimiter row. It has no text to number,
    /// so the line-number gutter skips it.
    static let collapsedRowAttribute = NSAttributedString.Key("app.plainsong.wysiwyg.tableCollapsedRow")
    enum Kind: Equatable { case header, delimiter, body }

    let generation: UInt64, rowRange: NSRange, kind: Kind
    let contentRanges: [NSRange], tabOffsets: [Int], paragraphStyle: NSParagraphStyle

    init(
        generation: UInt64, rowRange: NSRange, kind: Kind,
        contentRanges: [NSRange], tabOffsets: [Int], paragraphStyle: NSParagraphStyle
    ) {
        self.generation = generation
        self.rowRange = rowRange
        self.kind = kind
        self.contentRanges = contentRanges
        self.tabOffsets = tabOffsets
        self.paragraphStyle = paragraphStyle
        super.init()
    }

    /// Projects this row into `paragraph`, where the row starts at `rowLocation`.
    @discardableResult
    func project(into paragraph: NSMutableAttributedString, rowLocation: Int) -> [NSRange] {
        var structRuns: [NSRange] = []
        if kind == .delimiter {
            structRuns = [rowRange]
        } else {
            var cursor = rowRange.location
            for content in contentRanges {
                if content.location > cursor { structRuns.append(NSRange(cursor, content.location - cursor)) }
                cursor = max(cursor, NSMaxRange(content))
            }
            if NSMaxRange(rowRange) > cursor { structRuns.append(NSRange(cursor, NSMaxRange(rowRange) - cursor)) }
        }
        let delta = rowLocation - rowRange.location, tabs = Set(tabOffsets)
        let trailingStart = contentRanges.last.map(NSMaxRange) ?? NSMaxRange(rowRange)
        var trailing: [NSRange] = []
        for run in structRuns {
            let local = run.offset(by: delta)
            let units: [unichar] = (run.location ..< NSMaxRange(run)).map { tabs.contains($0) ? 0x0009 : 0x200B }
            paragraph.mutableString.replaceCharacters(
                in: local,
                with: String(utf16CodeUnits: units, count: units.count)
            )
            if kind != .delimiter, run.location >= trailingStart { trailing.append(local) }
        }
        if kind == .header {
            for content in contentRanges where content.length > 0 {
                Self.embolden(
                    paragraph,
                    in: content.offset(by: delta)
                )
            }
        }
        let whole = NSRange(0, paragraph.length)
        paragraph.addAttribute(.paragraphStyle, value: paragraphStyle, range: whole)
        if kind == .delimiter { paragraph.addAttribute(Self.collapsedRowAttribute, value: true, range: whole) }
        return trailing
    }

    /// Converts every font run in `range` to its bold variant (header cells).
    static func embolden(_ attributed: NSMutableAttributedString, in range: NSRange) {
        attributed.enumerateAttribute(.font, in: range) { val, run, _ in
            if let font = val as? NSFont {
                attributed.addAttribute(.font, value: EditorFontPalette.boldFont(for: font), range: run)
            }
        }
    }
}

/// Where a collapsed caret may rest in a presented table row: never on hidden structure.
enum WYSIWYGTableRowCaretSnap {
    /// Returns `offset` unchanged inside cell content (edges included) or outside the row.
    /// Between cells, `.nearest` uses the projected tab as the divider: TextKit returns the
    /// tab's own offset for a click in its left half and the next offset for its right half.
    static func snap(
        offset: Int, rowRange: NSRange, contentRanges: [NSRange], tabOffsets: [Int],
        preferring direction: WYSIWYGCaretSnap.Direction
    ) -> Int {
        let rowStart = rowRange.location, rowEnd = NSMaxRange(rowRange)
        guard offset >= rowStart, offset <= rowEnd, let first = contentRanges.first, let last = contentRanges.last
        else { return offset }
        if contentRanges.contains(where: { offset >= $0.location && offset <= NSMaxRange($0) }) { return offset }
        if offset < first.location { return direction == .backward ? rowStart : first.location }
        if offset > NSMaxRange(last) { return direction == .forward ? rowEnd : NSMaxRange(last) }
        for idx in 0 ..< contentRanges.count - 1 {
            let before = contentRanges[idx], after = contentRanges[idx + 1]
            guard offset > NSMaxRange(before), offset < after.location else { continue }
            switch direction {
            case .forward: return after.location
            case .backward: return NSMaxRange(before)
            case .nearest:
                let end = NSMaxRange(before)
                let div: Int = tabOffsets.first { $0 >= end && $0 < after.location } ?? end
                return offset <= div ? end : after.location
            }
        }
        return offset
    }
}

@MainActor
extension MarkdownSTTextView {
    private static var tableT0SpikeGeneration: UInt64 = 0

    func replaceTableRowMarkers(_ markers: [WYSIWYGTableRowPresentationMarker], generation: UInt64?) {
        guard let storage = (textContentManager as? NSTextContentStorage)?.textStorage else { return }
        let attr = WYSIWYGTableRowPresentationMarker.attribute
        var prev: [NSRange] = []
        if storage.length > 0 {
            let full = NSRange(0, storage.length)
            storage.enumerateAttribute(attr, in: full) { val, range, _ in if val != nil { prev.append(range) } }
        }
        wysiwygZeroWidthContentStorageDelegate?.tablePresentationGeneration = generation
        guard !prev.isEmpty || !markers.isEmpty else { return }
        preservingPresentationState(in: storage) {
            storage.beginEditing()
            prev.forEach { storage.removeAttribute(attr, range: $0) }
            for mk in markers where mk.rowRange.length > 0 && mk.rowRange.fits(inUTF16Length: storage.length) {
                storage.addAttribute(attr, value: mk, range: mk.rowRange)
            }
            storage.endEditing()
        }
        invalidatePresentationParagraphs(containing: prev + markers.map(\.rowRange))
    }

    /// The live marker of the presented row whose line contains `offset` (line end included).
    func wysiwygTableRowMarker(at offset: Int) -> WYSIWYGTableRowPresentationMarker? {
        guard let storage = (textContentManager as? NSTextContentStorage)?.textStorage,
              let gen = wysiwygZeroWidthContentStorageDelegate?.tablePresentationGeneration,
              offset >= 0, offset <= storage.length else { return nil }
        let attr = WYSIWYGTableRowPresentationMarker.attribute
        for probe in [offset, offset - 1] where probe >= 0 && probe < storage.length {
            if let mk = storage.attribute(attr, at: probe, effectiveRange: nil) as? WYSIWYGTableRowPresentationMarker,
               mk.generation == gen, offset >= mk.rowRange.location, offset <= NSMaxRange(mk.rowRange) { return mk }
        }
        return nil
    }

    @discardableResult
    func setWYSIWYGTableT0SpikeEnabled(_ isEnabled: Bool) -> Bool {
        guard isEnabled else {
            replaceTableRowMarkers([], generation: nil)
            return true
        }
        guard let parser = try? MarkdownSyntaxParser(), setWYSIWYGZeroWidthFoldingEnabled(true),
              let storage = (textContentManager as? NSTextContentStorage)?.textStorage else { return false }
        Self.tableT0SpikeGeneration &+= 1
        let gen = Self.tableT0SpikeGeneration, availW = textContainer.size.width - 2 * textContainer.lineFragmentPadding
        let src = storage.string, planner = WYSIWYGTablePresentationPlanner.self
        let regions = parser.foldPlan(
            in: src, fileKind: .markdown, visibleRange: NSRange(0, (src as NSString).length),
            selection: NSRange(0, 0), tableRegionsEnabled: true
        ).tableRegions
        let markers = regions.flatMap { reg in
            let own = reg.sourceRange.location < storage.length
                ? storage.attribute(.paragraphStyle, at: reg.sourceRange.location, effectiveRange: nil) : nil
            let style = (own as? NSParagraphStyle) ?? defaultParagraphStyle
            let layout = WYSIWYGTablePresentationPlanner.Layout(
                baseFont: font, baseStyle: style, availableWidth: availW, generation: gen
            )
            return planner.markers(for: reg, in: storage, layout: layout) ?? []
        }
        replaceTableRowMarkers(markers, generation: gen)
        return true
    }
}
