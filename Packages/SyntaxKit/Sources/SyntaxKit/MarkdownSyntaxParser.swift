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
    public static let inlineParsingLimit = 250_000
    public static let visibleHighlightMinimumLength = 4096

    let markdownParser: Parser
    let inlineParser: Parser
    private var cachedTSXParser: Parser?
    private var cachedTSXHighlightQuery: Query?
    private var cachedYAMLParser: Parser?
    private var cachedBlockSource: String?
    private var cachedBlockUnits: [UInt16] = []
    private var cachedBlockTree: MutableTree?

    public init() throws {
        markdownParser = Parser()
        inlineParser = Parser()
        try markdownParser.setLanguage(Language(language: tree_sitter_markdown()))
        try inlineParser.setLanguage(Language(language: tree_sitter_markdown_inline()))
    }

    public func tokens(in source: String, fileKind: FileKind) -> [MarkdownSyntaxToken] {
        analyze(
            fragment: MarkdownParseFragment(source),
            request: AnalysisRequest(
                fileKind: fileKind,
                parsesInlineMarkup: source.utf8.count <= Self.inlineParsingLimit,
                collectTokens: true,
                collectFolds: false,
                tableParseRange: nil
            )
        ).tokens
    }

    public func tokens(in source: String, fileKind: FileKind,
                       visibleRange requestedRange: NSRange) -> [MarkdownSyntaxToken]
    {
        tokens(
            in: source,
            fileKind: fileKind,
            expandedVisibleRange: Self.visibleHighlightRange(in: source, requestedRange: requestedRange)
        )
    }

    public func tokens(in source: String, fileKind: FileKind,
                       expandedVisibleRange range: NSRange) -> [MarkdownSyntaxToken]
    {
        guard let fragment = MarkdownParseFragment(source: source, range: range) else { return [] }
        return analyze(
            fragment: fragment,
            request: AnalysisRequest(
                fileKind: fileKind,
                parsesInlineMarkup: true,
                collectTokens: true,
                collectFolds: false,
                tableParseRange: nil
            )
        ).tokens
    }

    // swiftlint:disable large_tuple
    public func visibleTokensAndFoldPlan(
        in source: String,
        fileKind: FileKind,
        visibleRange requestedRange: NSRange,
        selection: NSRange,
        linkFoldingEnabled: Bool = false,
        tableRegionsEnabled: Bool = false
    ) -> (visibleRange: NSRange, tokens: [MarkdownSyntaxToken], foldPlan: WYSIWYGFoldPlan) {
        // swiftlint:enable large_tuple
        let sourceLength = (source as NSString).length
        guard sourceLength > 0 else {
            let empty = NSRange(location: 0, length: 0)
            return (
                empty,
                [],
                WYSIWYGFoldPlan(visibleRange: empty, regions: [], linkFoldingEnabled: linkFoldingEnabled)
            )
        }
        let parseRange = Self.wysiwygParseRange(
            in: source, requestedRange: requestedRange.clamped(toLength: sourceLength),
            tableRegionsEnabled: tableRegionsEnabled
        )
        let visibleRange = parseRange.range
        guard let fragment = MarkdownParseFragment(source: source, range: visibleRange) else {
            return (
                visibleRange,
                [],
                WYSIWYGFoldPlan(visibleRange: visibleRange, regions: [], linkFoldingEnabled: linkFoldingEnabled)
            )
        }
        let pass = analyze(
            fragment: fragment,
            request: AnalysisRequest(
                fileKind: fileKind,
                parsesInlineMarkup: true,
                collectTokens: true,
                collectFolds: true,
                tableParseRange: tableRegionsEnabled ? parseRange : nil
            )
        )
        let foldPlan = buildFoldPlan(
            output: pass,
            visibleRange: visibleRange, selection: selection.clamped(toLength: sourceLength),
            linkFoldingEnabled: linkFoldingEnabled
        )
        return (visibleRange, pass.tokens, foldPlan)
    }

    public func foldPlan(
        in source: String,
        fileKind: FileKind,
        visibleRange requestedRange: NSRange,
        selection: NSRange,
        tableRegionsEnabled: Bool = false
    ) -> WYSIWYGFoldPlan {
        let sourceLength = (source as NSString).length
        guard sourceLength > 0 else {
            return WYSIWYGFoldPlan(visibleRange: NSRange(location: 0, length: 0), regions: [])
        }
        let parseRange = Self.wysiwygParseRange(
            in: source, requestedRange: requestedRange.clamped(toLength: sourceLength),
            tableRegionsEnabled: tableRegionsEnabled
        )
        let visibleRange = parseRange.range
        guard let fragment = MarkdownParseFragment(source: source, range: visibleRange) else {
            return WYSIWYGFoldPlan(visibleRange: visibleRange, regions: [])
        }
        let pass = analyze(
            fragment: fragment,
            request: AnalysisRequest(
                fileKind: fileKind,
                parsesInlineMarkup: true,
                collectTokens: false,
                collectFolds: true,
                tableParseRange: tableRegionsEnabled ? parseRange : nil
            )
        )
        return buildFoldPlan(
            output: pass,
            visibleRange: visibleRange, selection: selection.clamped(toLength: sourceLength),
            linkFoldingEnabled: false
        )
    }

    public static func visibleHighlightRange(in source: String, requestedRange: NSRange) -> NSRange {
        let nsSource = source as NSString
        guard nsSource.length > 0 else { return NSRange(location: 0, length: 0) }
        let clamped = requestedRange.clamped(toLength: nsSource.length)
        let startLocation = min(max(clamped.location, 0), nsSource.length - 1)
        let lastLocation = min(max(NSMaxRange(clamped) - 1, startLocation), nsSource.length - 1)
        let startLine = nsSource.markdownLineRange(containing: startLocation)
        let endLine = nsSource.markdownLineRange(containing: lastLocation)
        let start = startLine.location
        var end = NSMaxRange(endLine)
        if end - start < visibleHighlightMinimumLength {
            let seed = min(max(min(nsSource.length, start + visibleHighlightMinimumLength), 0), nsSource.length - 1)
            end = max(end, NSMaxRange(nsSource.markdownLineRange(containing: seed)))
        }
        return MarkdownFenceScanner.contextRange(
            in: source, expanding: NSRange(location: start, length: max(0, end - start))
        ).clamped(toLength: nsSource.length)
    }

    func tsxResources() -> (parser: Parser, query: Query)? {
        if let cachedTSXParser, let cachedTSXHighlightQuery { return (cachedTSXParser, cachedTSXHighlightQuery) }
        let parser = Parser()
        let language = Language(language: tree_sitter_tsx())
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
           ExactSourceText.matches(cachedSource, text)
        {
            return cachedTree
        }
        let nsText = text as NSString
        let newLength = nsText.length
        if newLength >= 2048, let oldTree = cachedBlockTree, !cachedBlockUnits.isEmpty,
           abs(newLength - cachedBlockUnits.count) <= max(4096, newLength / 2)
        {
            var newUnits = [UInt16](repeating: 0, count: newLength)
            nsText.getCharacters(&newUnits, range: NSRange(location: 0, length: newLength))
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
        if newLength >= 2048 {
            var units = [UInt16](repeating: 0, count: newLength)
            nsText.getCharacters(&units, range: NSRange(location: 0, length: newLength))
            cachedBlockUnits = units
        } else {
            cachedBlockUnits = []
        }
        return tree
    }

    private static func incrementalEdit(from old: [UInt16], to new: [UInt16]) -> InputEdit? {
        let minLen = min(old.count, new.count)
        var prefix = 0
        while prefix < minLen, old[prefix] == new[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < minLen - prefix, old[old.count - 1 - suffix] == new[new.count - 1 - suffix] {
            suffix += 1
        }
        let oldEnd = old.count - suffix
        let newEnd = new.count - suffix
        guard prefix > 0 || suffix > 0 else { return nil }
        let startPt = point(at: prefix, in: old, from: 0, starting: .zero)
        let oldEndPt = point(at: oldEnd, in: old, from: prefix, starting: startPt)
        let newEndPt = point(at: newEnd, in: new, from: prefix, starting: startPt)
        return InputEdit(
            startByte: prefix * 2, oldEndByte: oldEnd * 2, newEndByte: newEnd * 2,
            startPoint: startPt, oldEndPoint: oldEndPt, newEndPoint: newEndPt
        )
    }

    private static func point(at target: Int, in units: [UInt16], from start: Int, starting base: Point) -> Point {
        var row = Int(base.row)
        var colBytes = Int(base.column)
        for idx in start ..< target {
            if units[idx] == 10 { row += 1; colBytes = 0 } else { colBytes += 2 }
        }
        return Point(row: row, column: colBytes)
    }

    private static func wysiwygParseRange(
        in source: String, requestedRange: NSRange, tableRegionsEnabled: Bool
    ) -> WYSIWYGTableParseRange {
        let visible = visibleHighlightRange(in: source, requestedRange: requestedRange)
        return tableRegionsEnabled ? tableParseRange(in: source, expanding: visible) :
            WYSIWYGTableParseRange(range: visible)
    }
}
