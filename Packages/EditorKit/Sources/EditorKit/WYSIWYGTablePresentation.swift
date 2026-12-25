import AppKit
import CoreText
import MarkdownCore
import SyntaxKit

/// Measures columns and places tab stops for eligible WYSIWYG tables.
@MainActor
enum WYSIWYGTablePresentationPlanner {
    static let cellPadding: CGFloat = 8

    struct Context {
        let baseFont: NSFont
        let baseParagraphStyle: NSParagraphStyle
        let availableWidth: CGFloat
        let generation: UInt64
    }

    struct Columns {
        let widths: [CGFloat]
        let contentLefts: [CGFloat]
        let alignments: [MarkdownTableRowStructure.Alignment]
        let hasLeadingPipe: Bool
        let totalWidth: CGFloat
    }

    static func markers(
        for region: WYSIWYGTableRegion,
        in text: NSAttributedString,
        context: Context
    ) -> [WYSIWYGTableRowPresentationMarker]? {
        guard region.isEligible, NSMaxRange(region.sourceRange) <= text.length else { return nil }
        let rows = region.rows
        let cellWidths: [[CGFloat]] = rows.enumerated().map { rowIndex, row in
            rowIndex == 1 ? [] : row.cells.map { cell in
                presentedWidth(of: cell.contentRange, in: text, baseFont: context.baseFont, isHeader: rowIndex == 0)
            }
        }
        let cols = columns(rows: rows, cellWidths: cellWidths, baseFont: context.baseFont)
        guard cols.totalWidth <= context.availableWidth else { return nil }
        let collapsedStyle = collapsedRowStyle(base: context.baseParagraphStyle, font: context.baseFont)

        return rows.enumerated().map { rowIndex, row in
            let kind: WYSIWYGTableRowPresentationMarker
                .Kind = rowIndex == 0 ? .header : (rowIndex == 1 ? .delimiter : .body)
            return WYSIWYGTableRowPresentationMarker(
                generation: context.generation,
                rowRange: row.lineRange,
                kind: kind,
                contentRanges: kind == .delimiter ? [] : row.cells.map(\.contentRange),
                tabOffsets: kind == .delimiter ? [] : tabOffsets(of: row),
                paragraphStyle: kind == .delimiter
                    ? collapsedStyle
                    : rowStyle(base: context.baseParagraphStyle, cellWidths: cellWidths[rowIndex], columns: cols)
            )
        }
    }

    static func columns(rows: [MarkdownTableRowStructure], cellWidths: [[CGFloat]], baseFont: NSFont) -> Columns {
        let header = rows[0]
        var widths = [CGFloat](repeating: baseFont.pointSize, count: header.cells.count)
        for row in cellWidths {
            for (column, width) in row.enumerated() {
                widths[column] = max(widths[column], width)
            }
        }
        var contentLefts: [CGFloat] = []
        var cursor: CGFloat = 0
        for column in widths.indices {
            let leftPadding = column == 0 && !header.hasLeadingPipe ? 0 : cellPadding
            contentLefts.append(cursor + leftPadding)
            cursor = contentLefts[column] + widths[column] + cellPadding
        }
        return Columns(
            widths: widths, contentLefts: contentLefts,
            alignments: rows[1].cells.map(\.alignment),
            hasLeadingPipe: header.hasLeadingPipe, totalWidth: cursor
        )
    }

    static func collapsedRowStyle(base: NSParagraphStyle, font: NSFont) -> NSParagraphStyle {
        let style = base.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
        let height = collapsedRowHeight(for: font)
        style.tabStops = []
        style.minimumLineHeight = height
        style.maximumLineHeight = height
        style.lineHeightMultiple = 0
        style.paragraphSpacing = 0
        style.paragraphSpacingBefore = 0
        return style
    }

    static func collapsedRowHeight(for font: NSFont) -> CGFloat {
        ((font.ascender - font.descender + font.leading) / 2).rounded(.up)
    }

    static func tabOffsets(of row: MarkdownTableRowStructure) -> [Int] {
        row.cells.compactMap { cell in
            let boundary = cell.rawRange.location - 1
            return boundary >= row.lineRange.location ? boundary : nil
        }
    }

    static func rowStyle(base: NSParagraphStyle, cellWidths: [CGFloat], columns: Columns) -> NSParagraphStyle {
        var stops: [NSTextTab] = []
        for (column, cellWidth) in cellWidths.enumerated() where column > 0 || columns.hasLeadingPipe {
            let slack = max(0, columns.widths[column] - cellWidth)
            let offset: CGFloat = switch columns.alignments[column] {
            case .none, .left: 0
            case .center: slack / 2
            case .right: slack
            }
            stops.append(NSTextTab(textAlignment: .left, location: columns.contentLefts[column] + offset))
        }
        let style = base.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
        style.tabStops = stops
        return style
    }

    static func presentedWidth(
        of range: NSRange, in text: NSAttributedString, baseFont: NSFont, isHeader: Bool
    ) -> CGFloat {
        guard range.length > 0, NSMaxRange(range) <= text.length,
              let content = text.attributedSubstring(from: range).mutableCopy() as? NSMutableAttributedString
        else { return 0 }
        let whole = NSRange(location: 0, length: content.length)
        var fontless: [NSRange] = []
        var folded: [NSRange] = []
        content.enumerateAttributes(in: whole) { attributes, run, _ in
            if attributes[.font] == nil { fontless.append(run) }
            if WYSIWYGInlineFoldPresentation.containsFoldedDelimiterAttributes(attributes) { folded.append(run) }
        }
        for run in fontless {
            content.addAttribute(.font, value: baseFont, range: run)
        }
        for run in folded {
            content.mutableString.replaceCharacters(in: run, with: String(repeating: "\u{200B}", count: run.length))
        }
        if isHeader { WYSIWYGTableRowPresentationMarker.embolden(content, in: whole) }
        let line = CTLineCreateWithAttributedString(content)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }
}

/// Attribute carried by raw backing ranges of a presented table row.
final class WYSIWYGTableRowPresentationMarker: NSObject {
    static let attribute = NSAttributedString.Key("app.plainsong.wysiwyg.tableRowPresentation")
    static let collapsedRowAttribute = NSAttributedString.Key("app.plainsong.wysiwyg.tableCollapsedRow")

    enum Kind: Equatable { case header, delimiter, body }

    let generation: UInt64
    let rowRange: NSRange
    let kind: Kind
    let contentRanges: [NSRange]
    let tabOffsets: [Int]
    let paragraphStyle: NSParagraphStyle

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

    var structuralRanges: [NSRange] {
        guard kind != .delimiter else { return [rowRange] }
        var runs: [NSRange] = []
        var cursor = rowRange.location
        for content in contentRanges {
            if content.location > cursor { runs.append(NSRange(location: cursor, length: content.location - cursor)) }
            cursor = max(cursor, NSMaxRange(content))
        }
        if NSMaxRange(rowRange) > cursor {
            runs.append(NSRange(location: cursor, length: NSMaxRange(rowRange) - cursor))
        }
        return runs
    }

    /// Projects this row into `paragraph` and returns paragraph-relative trailing structural ranges
    /// for 0.01 pt hanging-space conversion.
    @discardableResult
    func project(into paragraph: NSMutableAttributedString, rowLocation: Int) -> [NSRange] {
        let delta = rowLocation - rowRange.location
        let tabs = Set(tabOffsets)
        let trailingStart = contentRanges.last.map(NSMaxRange) ?? NSMaxRange(rowRange)
        var trailingRanges: [NSRange] = []
        for run in structuralRanges {
            let localRun = run.offset(by: delta)
            let units: [unichar] = (run.location ..< NSMaxRange(run)).map { tabs.contains($0) ? 0x0009 : 0x200B }
            paragraph.mutableString.replaceCharacters(
                in: localRun, with: String(utf16CodeUnits: units, count: units.count)
            )
            if kind != .delimiter, run.location >= trailingStart { trailingRanges.append(localRun) }
        }
        if kind == .header {
            for content in contentRanges where content.length > 0 {
                Self.embolden(paragraph, in: content.offset(by: delta))
            }
        }
        let whole = NSRange(location: 0, length: paragraph.length)
        paragraph.addAttribute(.paragraphStyle, value: paragraphStyle, range: whole)
        if kind == .delimiter { paragraph.addAttribute(Self.collapsedRowAttribute, value: true, range: whole) }
        return trailingRanges
    }

    /// Converts every font run in `range` to a CJK-safe bold variant without `NSFontManager`.
    static func embolden(_ attributed: NSMutableAttributedString, in range: NSRange) {
        attributed.enumerateAttribute(.font, in: range) { value, run, _ in
            guard let font = value as? NSFont else { return }
            attributed.addAttribute(.font, value: EditorFontPalette.boldFont(for: font), range: run)
        }
    }
}

enum WYSIWYGTableRowCaretSnap {
    static func snap(
        offset: Int,
        rowRange: NSRange,
        contentRanges: [NSRange],
        tabOffsets: [Int],
        preferring direction: WYSIWYGCaretSnap.Direction
    ) -> Int {
        let rowStart = rowRange.location, rowEnd = NSMaxRange(rowRange)
        guard offset >= rowStart, offset <= rowEnd,
              let first = contentRanges.first, let last = contentRanges.last
        else { return offset }
        if contentRanges.contains(where: { offset >= $0.location && offset <= NSMaxRange($0) }) { return offset }
        if offset < first.location { return direction == .backward ? rowStart : first.location }
        if offset > NSMaxRange(last) { return direction == .forward ? rowEnd : NSMaxRange(last) }
        for index in 0 ..< contentRanges.count - 1 {
            let before = contentRanges[index], after = contentRanges[index + 1]
            guard offset > NSMaxRange(before), offset < after.location else { continue }
            switch direction {
            case .forward: return after.location
            case .backward: return NSMaxRange(before)
            case .nearest:
                let divider = tabOffsets.first { $0 >= NSMaxRange(before) && $0 < after.location } ?? NSMaxRange(before)
                return offset <= divider ? NSMaxRange(before) : after.location
            }
        }
        return offset
    }
}

// MARK: - TextView Table Presentation & T0 Hook

@MainActor
extension MarkdownSTTextView {
    private static var tableT0SpikeGeneration: UInt64 = 0

    func applyWYSIWYGTableRowPresentationMarkers(
        _ markers: [WYSIWYGTableRowPresentationMarker], generation: UInt64
    ) {
        guard let textStorage = (textContentManager as? NSTextContentStorage)?.textStorage else { return }
        let previousRows = tableRowMarkerRanges(in: textStorage)
        wysiwygZeroWidthContentStorageDelegate?.tablePresentationGeneration = generation
        performPresentationAttributeMutation(in: textStorage) {
            textStorage.beginEditing()
            for range in previousRows {
                textStorage.removeAttribute(WYSIWYGTableRowPresentationMarker.attribute, range: range)
            }
            for marker in markers {
                let target = marker.rowRange.clamped(toLength: textStorage.length)
                if target == marker.rowRange, target.length > 0 {
                    textStorage.addAttribute(WYSIWYGTableRowPresentationMarker.attribute, value: marker, range: target)
                }
            }
            textStorage.endEditing()
        }
        invalidatePresentationParagraphs(containing: previousRows + markers.map(\.rowRange))
    }

    func removeAllWYSIWYGTableRowPresentationMarkers() {
        guard let textStorage = (textContentManager as? NSTextContentStorage)?.textStorage else { return }
        let previousRows = tableRowMarkerRanges(in: textStorage)
        wysiwygZeroWidthContentStorageDelegate?.tablePresentationGeneration = nil
        guard !previousRows.isEmpty else { return }
        performPresentationAttributeMutation(in: textStorage) {
            textStorage.beginEditing()
            for range in previousRows {
                textStorage.removeAttribute(WYSIWYGTableRowPresentationMarker.attribute, range: range)
            }
            textStorage.endEditing()
        }
        invalidatePresentationParagraphs(containing: previousRows)
    }

    func wysiwygTableRowMarker(at offset: Int) -> WYSIWYGTableRowPresentationMarker? {
        guard let textStorage = (textContentManager as? NSTextContentStorage)?.textStorage,
              let generation = wysiwygZeroWidthContentStorageDelegate?.tablePresentationGeneration,
              offset >= 0, offset <= textStorage.length
        else { return nil }
        for probe in [offset, offset - 1] where probe >= 0 && probe < textStorage.length {
            if let marker = textStorage.attribute(
                   WYSIWYGTableRowPresentationMarker.attribute, at: probe, effectiveRange: nil
               ) as? WYSIWYGTableRowPresentationMarker,
               marker.generation == generation,
               offset >= marker.rowRange.location, offset <= NSMaxRange(marker.rowRange)
            {
                return marker
            }
        }
        return nil
    }

    func wysiwygTablePresentationSnappedCaretOffset(
        _ offset: Int, preferring direction: WYSIWYGCaretSnap.Direction
    ) -> Int? {
        guard let marker = wysiwygTableRowMarker(at: offset), marker.kind != .delimiter else { return nil }
        let snapped = WYSIWYGTableRowCaretSnap.snap(
            offset: offset, rowRange: marker.rowRange, contentRanges: marker.contentRanges,
            tabOffsets: marker.tabOffsets, preferring: direction
        )
        return snapped == offset ? nil : snapped
    }

    @discardableResult
    func setWYSIWYGTableT0SpikeEnabled(_ isEnabled: Bool) -> Bool {
        guard isEnabled else { removeAllWYSIWYGTableRowPresentationMarkers(); return true }
        guard let parser = try? MarkdownSyntaxParser(),
              setWYSIWYGZeroWidthFoldingEnabled(true),
              let textStorage = (textContentManager as? NSTextContentStorage)?.textStorage
        else { return false }
        Self.tableT0SpikeGeneration &+= 1
        let generation = Self.tableT0SpikeGeneration
        let availableWidth = textContainer.size.width - 2 * textContainer.lineFragmentPadding
        let source = textStorage.string
        let regions = parser.foldPlan(
            in: source, fileKind: .markdown,
            visibleRange: NSRange(location: 0, length: (source as NSString).length),
            selection: NSRange(location: 0, length: 0), tableRegionsEnabled: true
        ).tableRegions
        let markers = regions.flatMap { region in
            let rowStart = region.sourceRange.location
            let paragraphStyle = rowStart < textStorage.length
                ? textStorage.attribute(.paragraphStyle, at: rowStart, effectiveRange: nil) as? NSParagraphStyle
                : nil
            return WYSIWYGTablePresentationPlanner.markers(
                for: region, in: textStorage,
                context: WYSIWYGTablePresentationPlanner.Context(
                    baseFont: font, baseParagraphStyle: paragraphStyle ?? defaultParagraphStyle,
                    availableWidth: availableWidth, generation: generation
                )
            ) ?? []
        }
        applyWYSIWYGTableRowPresentationMarkers(markers, generation: generation)
        return true
    }

    private func tableRowMarkerRanges(in textStorage: NSTextStorage) -> [NSRange] {
        guard textStorage.length > 0 else { return [] }
        var ranges: [NSRange] = []
        textStorage.enumerateAttribute(
            WYSIWYGTableRowPresentationMarker.attribute, in: NSRange(location: 0, length: textStorage.length)
        ) { value, range, _ in
            if value != nil { ranges.append(range) }
        }
        return ranges
    }
}
