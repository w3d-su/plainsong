import Foundation
import MarkdownCore
import SwiftTreeSitter
import TreeSitterMarkdown
import TreeSitterMarkdownInline
import TreeSitterTSXFixed
import TreeSitterYAMLFixed

/// Shared Markdown and MDX parser for Mac and iOS source mode.
/// Ranges are absolute UTF-16 offsets into the `String` passed to that call.
public final class MarkdownSyntaxParser {
    public static let inlineParsingLimit = 250_000, visibleHighlightMinimumLength = 4096

    let markdownParser = Parser(), inlineParser = Parser()
    var inlineTrees = InlineTreeCache()
    private var cachedTSXParser: Parser?, cachedTSXHighlightQuery: Query?, cachedYAMLParser: Parser?
    private var cachedBlockSource: String?, cachedBlockUnits: [UInt16] = [], cachedBlockTree: MutableTree?

    public init() throws {
        try markdownParser.setLanguage(Language(language: tree_sitter_markdown()))
        try inlineParser.setLanguage(Language(language: tree_sitter_markdown_inline()))
    }

    public func tokens(in source: String, fileKind: FileKind) -> [MarkdownSyntaxToken] {
        let req = AnalysisRequest(fileKind: fileKind, parsesInlineMarkup: source.utf8.count <= Self.inlineParsingLimit)
        return analyze(fragment: MarkdownParseFragment(source), request: req).tokens
    }

    public func tokens(
        in source: String, fileKind: FileKind, visibleRange requestedRange: NSRange
    ) -> [MarkdownSyntaxToken] {
        let expanded = Self.visibleHighlightRange(in: source, requestedRange: requestedRange)
        return tokens(in: source, fileKind: fileKind, expandedVisibleRange: expanded)
    }

    public func tokens(
        in source: String, fileKind: FileKind, expandedVisibleRange range: NSRange
    ) -> [MarkdownSyntaxToken] {
        analyzeVisible(range, of: source, request: AnalysisRequest(fileKind: fileKind))?.tokens ?? []
    }

    // swiftlint:disable large_tuple
    public func visibleTokensAndFoldPlan(
        in source: String, fileKind: FileKind, visibleRange requestedRange: NSRange, selection: NSRange,
        linkFoldingEnabled: Bool = false, tableRegionsEnabled: Bool = false
    ) -> (visibleRange: NSRange, tokens: [MarkdownSyntaxToken], foldPlan: WYSIWYGFoldPlan) {
        // swiftlint:enable large_tuple
        let opts = FoldOptions(fileKind: fileKind, tokens: true, links: linkFoldingEnabled, tables: tableRegionsEnabled)
        return analyzeFoldPlan(in: source, visibleRange: requestedRange, selection: selection, options: opts)
    }

    public func foldPlan(
        in source: String, fileKind: FileKind, visibleRange requestedRange: NSRange,
        selection: NSRange, tableRegionsEnabled: Bool = false
    ) -> WYSIWYGFoldPlan {
        let opts = FoldOptions(fileKind: fileKind, tokens: false, links: false, tables: tableRegionsEnabled)
        return analyzeFoldPlan(in: source, visibleRange: requestedRange, selection: selection, options: opts).foldPlan
    }

    private struct FoldOptions { let fileKind: FileKind, tokens: Bool, links: Bool, tables: Bool }

    // swiftlint:disable large_tuple
    private func analyzeFoldPlan(
        in source: String, visibleRange requestedRange: NSRange, selection: NSRange, options: FoldOptions
    ) -> (visibleRange: NSRange, tokens: [MarkdownSyntaxToken], foldPlan: WYSIWYGFoldPlan) {
        // swiftlint:enable large_tuple
        let len = (source as NSString).length
        guard len > 0 else {
            return (
                NSRange(0, 0),
                [],
                WYSIWYGFoldPlan(visibleRange: NSRange(0, 0), regions: [], linkFoldingEnabled: options.links)
            )
        }
        let visible = Self.visibleHighlightRange(in: source, requestedRange: requestedRange.clamped(toLength: len))
        let tpr = options.tables ? Self
            .tableParseRange(in: source, expanding: visible) : WYSIWYGTableParseRange(range: visible)
        let req = AnalysisRequest(
            fileKind: options.fileKind, collectTokens: options.tokens,
            collectFolds: true, tableParseRange: options.tables ? tpr : nil
        )
        guard let pass = analyzeVisible(tpr.range, of: source, request: req) else {
            let none = WYSIWYGFoldPlan(visibleRange: tpr.range, regions: [], linkFoldingEnabled: options.links)
            return (tpr.range, [], none)
        }
        let start = pass.start ?? tpr.range.location, range = NSRange(start, NSMaxRange(tpr.range) - start)
        let plan = buildFoldPlan(
            output: pass, visibleRange: range, selection: selection.clamped(toLength: len),
            linkFoldingEnabled: options.links
        )
        return (range, pass.tokens, plan)
    }

    /// Analyzes a line-aligned part of `source` with the lines above it that give it its meaning.
    private func analyzeVisible(_ range: NSRange, of source: String, request: AnalysisRequest) -> PassOutput? {
        guard range.location >= 0, range.length >= 0, NSMaxRange(range) <= (source as NSString).length
        else { return nil }
        let start = MarkdownBlockStart.context(of: range, in: source)
        let fragment = MarkdownParseFragment(source: source, range: NSRange(start, NSMaxRange(range) - start))
        var request = request
        request.visibleStart = start < range.location ? range.location : nil
        request.reusesInlineTrees = true
        inlineTrees.beginAnalysis()
        return fragment.map { analyze(fragment: $0, request: request) }
    }

    /// Expands viewport ranges to whole lines plus lightweight Markdown context.
    ///
    /// This intentionally keeps tokenization visible-range-first: callers do not parse
    /// the full document on the edit path. The only document-wide work here is
    /// `MarkdownFenceScanner`'s linear line scan (frontmatter and fence state), so
    /// visible code-block lines keep their Markdown context.
    public static func visibleHighlightRange(in source: String, requestedRange: NSRange) -> NSRange {
        let nsSource = source as NSString
        guard nsSource.length > 0 else { return NSRange(0, 0) }
        let clamped = requestedRange.clamped(toLength: nsSource.length)
        let startLoc = min(clamped.location, nsSource.length - 1)
        let lastLoc = min(max(NSMaxRange(clamped) - 1, startLoc), nsSource.length - 1)
        let start = nsSource.markdownLineBounds(containing: startLoc).start
        var end = nsSource.markdownLineBounds(containing: lastLoc).end
        if end - start < visibleHighlightMinimumLength {
            let seed = min(start + visibleHighlightMinimumLength, nsSource.length - 1)
            end = max(end, nsSource.markdownLineBounds(containing: seed).end)
        }
        return MarkdownFenceScanner.contextRange(in: source, expanding: NSRange(start, max(0, end - start)))
            .clamped(toLength: nsSource.length)
    }

    func tsxResources() -> (parser: Parser, query: Query)? {
        if let cachedTSXParser, let cachedTSXHighlightQuery { return (cachedTSXParser, cachedTSXHighlightQuery) }
        let parser = Parser(), language = Language(language: tree_sitter_tsx())
        guard (try? parser.setLanguage(language)) != nil,
              let query = try? Query(language: language, data: Data(Self.tsxHighlightQuerySource.utf8))
        else { return nil }
        cachedTSXParser = parser
        cachedTSXHighlightQuery = query
        return (parser, query)
    }

    func yamlParserForHighlighting() -> Parser? {
        if let cachedYAMLParser { return cachedYAMLParser }
        let parser = Parser()
        guard (try? parser.setLanguage(Language(language: tree_sitter_yaml()))) != nil else { return nil }
        cachedYAMLParser = parser
        return parser
    }

    /// Reuses an identical cached tree in O(1), or applies an incremental `InputEdit`
    /// when a larger document/fragment changes locally.
    func parseBlockTree(_ text: String) -> MutableTree? {
        if let cachedSource = cachedBlockSource, let cachedTree = cachedBlockTree,
           ExactSourceText.matches(cachedSource, text) { return cachedTree }
        let nsText = text as NSString, newLength = nsText.length
        if newLength >= 2048, let oldTree = cachedBlockTree, !cachedBlockUnits.isEmpty,
           abs(newLength - cachedBlockUnits.count) <= max(4096, newLength / 2)
        {
            let newUnits = Self.utf16Units(of: nsText)
            if let edit = Self.incrementalEdit(from: cachedBlockUnits, to: newUnits) {
                oldTree.edit(edit)
                let byteCount = newUnits.count * 2
                let reparsed = newUnits.withUnsafeBytes { raw in
                    markdownParser.parse(tree: oldTree) { byteOffset, _ in
                        guard byteOffset >= 0, byteOffset < byteCount else { return nil }
                        return Data(bytes: raw.baseAddress! + byteOffset, count: min(16384, byteCount - byteOffset))
                    }
                }
                if let reparsed {
                    cachedBlockSource = text
                    cachedBlockUnits = newUnits
                    cachedBlockTree = reparsed
                    return reparsed
                }
            }
        }
        guard let tree = markdownParser.parse(text) else { return nil }
        cachedBlockSource = text
        cachedBlockTree = tree
        cachedBlockUnits = newLength >= 2048 ? Self.utf16Units(of: nsText) : []
        return tree
    }

    private static func utf16Units(of nsText: NSString) -> [UInt16] {
        var units = [UInt16](repeating: 0, count: nsText.length)
        nsText.getCharacters(&units, range: NSRange(0, nsText.length))
        return units
    }

    private static func incrementalEdit(from old: [UInt16], to new: [UInt16]) -> InputEdit? {
        let minLen = min(old.count, new.count)
        var prefix = 0, suffix = 0
        while prefix < minLen, old[prefix] == new[prefix] {
            prefix += 1
        }
        while suffix < minLen - prefix, old[old.count - 1 - suffix] == new[new.count - 1 - suffix] {
            suffix += 1
        }
        guard prefix > 0 || suffix > 0 else { return nil }
        let oldEnd = old.count - suffix, newEnd = new.count - suffix
        let startPt = point(at: prefix, in: old, from: 0, starting: .zero)
        return InputEdit(
            startByte: prefix * 2, oldEndByte: oldEnd * 2, newEndByte: newEnd * 2, startPoint: startPt,
            oldEndPoint: point(at: oldEnd, in: old, from: prefix, starting: startPt),
            newEndPoint: point(at: newEnd, in: new, from: prefix, starting: startPt)
        )
    }

    private static func point(at target: Int, in units: [UInt16], from start: Int, starting base: Point) -> Point {
        var row = Int(base.row), colBytes = Int(base.column)
        for idx in start ..< target {
            if units[idx] == 10 {
                row += 1
                colBytes = 0
            } else { colBytes += 2 }
        }
        return Point(row: row, column: colBytes)
    }
}
