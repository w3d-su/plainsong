import Foundation
import MarkdownCore
import SwiftTreeSitter

extension MarkdownSyntaxParser {
    struct AnalysisRequest {
        let fileKind: FileKind
        let parsesInlineMarkup: Bool
        let collectTokens: Bool
        let collectFolds: Bool
        let tableParseRange: WYSIWYGTableParseRange?
    }

    struct AnalysisOutput {
        var tokens: [MarkdownSyntaxToken] = []
        var candidates: [WYSIWYGFoldCandidate] = []
        var imageRegions: [MarkdownInlineImageRegion] = []
        var tableRegions: [WYSIWYGTableRegion] = []
    }

    struct PassContext {
        let nsFragment: NSString
        let base: Int
        let isMDX: Bool
        let parsesInline: Bool
        let collectTokens: Bool
        let collectFolds: Bool
        let frontmatterRangeAtEOF: NSRange?
        let tableParseRange: WYSIWYGTableParseRange?
    }

    struct PassAccumulator {
        var tokens: [MarkdownSyntaxToken] = []
        var candidates: [WYSIWYGFoldCandidate] = []
        var seenCandidates: Set<WYSIWYGFoldCandidate> = []
        var imageRegions: [MarkdownInlineImageRegion] = []
        var tableRegions: [WYSIWYGTableRegion] = []
        var mdxHTMLBlocks: [NSRange] = []
        var mdxInlineHTMLs: [NSRange] = []
    }

    private struct InlineContext {
        let source: String
        let nsSource: NSString
        let localBase: Int
        let docBase: Int
        let wantTokens: Bool
        let wantMDXHTML: Bool
        let wantFolds: Bool

        func withoutMDXHTML() -> Self {
            Self(
                source: source, nsSource: nsSource, localBase: localBase, docBase: docBase,
                wantTokens: wantTokens, wantMDXHTML: false, wantFolds: wantFolds
            )
        }
    }

    private static let listMarkerTypes: Set<String> = [
        "list_marker_plus", "list_marker_minus", "list_marker_star", "list_marker_dot",
        "list_marker_parenthesis", "task_list_marker_checked", "task_list_marker_unchecked",
    ]

    func analyze(fragment: MarkdownParseFragment, request: AnalysisRequest) -> AnalysisOutput {
        guard !fragment.text.isEmpty, let tree = parseBlockTree(fragment.text), let root = tree.rootNode else {
            return AnalysisOutput()
        }
        let nsFragment = fragment.text as NSString
        let ctx = PassContext(
            nsFragment: nsFragment, base: fragment.base, isMDX: request.fileKind == .mdx,
            parsesInline: request.parsesInlineMarkup, collectTokens: request.collectTokens,
            collectFolds: request.collectFolds, frontmatterRangeAtEOF: fragment.frontmatterRangeAtEOF,
            tableParseRange: request.tableParseRange
        )
        var acc = PassAccumulator()
        visitBlock(root, ctx: ctx, isNested: false, skipFolds: false, acc: &acc)
        if request.collectTokens, ctx.isMDX {
            appendMDXTokens(
                in: nsFragment, htmlBlocks: acc.mdxHTMLBlocks, inlineHTMLs: acc.mdxInlineHTMLs,
                canParseTSX: request.parsesInlineMarkup, to: &acc.tokens
            )
        }
        return AnalysisOutput(
            tokens: request.collectTokens ? fragment.documentTokens(acc.tokens) : [],
            candidates: acc.candidates,
            imageRegions: acc.imageRegions,
            tableRegions: acc.tableRegions
        )
    }

    private func visitBlock(
        _ node: Node, ctx: PassContext, isNested: Bool, skipFolds: Bool, acc: inout PassAccumulator
    ) {
        let type = node.nodeType ?? ""
        if visitLeafBlock(node, ctx: ctx, isNested: isNested, skipFolds: skipFolds, acc: &acc) {
            return
        }
        visitContainerNode(node, type: type, ctx: ctx, skipFolds: skipFolds, acc: &acc)
        let nextSkipFolds = skipFolds || (type == "paragraph" && ctx.isMDX && isMDXESMBlock(
            node,
            storage: ctx.nsFragment
        ))
        let childNested = isNested || !(type == "document" || type == "section")
        for idx in 0 ..< node.childCount {
            if let child = node.child(at: idx) {
                visitBlock(child, ctx: ctx, isNested: childNested, skipFolds: nextSkipFolds, acc: &acc)
            }
        }
    }

    private func visitLeafBlock(
        _ node: Node, ctx: PassContext, isNested: Bool, skipFolds: Bool, acc: inout PassAccumulator
    ) -> Bool {
        switch node.nodeType ?? "" {
        case "minus_metadata", "plus_metadata":
            visitMetadataBlock(node, ctx: ctx, acc: &acc)
        case "fenced_code_block", "indented_code_block":
            visitCodeBlock(node, ctx: ctx, acc: &acc)
        case "html_block":
            if ctx.collectTokens, ctx.isMDX, ctx.parsesInline { acc.mdxHTMLBlocks.append(nsRange(for: node)) }
        case "pipe_table":
            visitPipeTableBlock(node, ctx: ctx, isNested: isNested, skipFolds: skipFolds, acc: &acc)
        case "inline":
            visitInlineNode(node, ctx: ctx, skipFolds: skipFolds, acc: &acc)
        default:
            return false
        }
        return true
    }

    private func visitContainerNode(
        _ node: Node, type: String, ctx: PassContext, skipFolds: Bool, acc: inout PassAccumulator
    ) {
        if type == "atx_heading" || type == "setext_heading" {
            if ctx.collectTokens { appendHeadingTokens(from: node, to: &acc.tokens) }
            if ctx.collectFolds, !skipFolds,
               let cand = headingCandidate(from: node, storage: ctx.nsFragment, baseLocation: ctx.base),
               acc.seenCandidates.insert(cand).inserted
            {
                acc.candidates.append(cand)
            }
        } else if ctx.collectTokens, Self.listMarkerTypes.contains(type) {
            acc.tokens.append(MarkdownSyntaxToken(kind: .listMarker, range: nsRange(for: node)))
        } else if ctx.collectTokens, type == "block_quote_marker" {
            acc.tokens.append(MarkdownSyntaxToken(kind: .quoteMarker, range: nsRange(for: node)))
        }
    }

    private func visitMetadataBlock(_ node: Node, ctx: PassContext, acc: inout PassAccumulator) {
        guard ctx.collectTokens else { return }
        let range = ctx.frontmatterRangeAtEOF ?? nsRange(for: node)
        acc.tokens.append(MarkdownSyntaxToken(kind: .frontmatter, range: range))
        appendYAMLTokens(from: node, nsFragment: ctx.nsFragment, to: &acc.tokens)
    }

    private func visitCodeBlock(_ node: Node, ctx: PassContext, acc: inout PassAccumulator) {
        guard ctx.collectTokens else { return }
        acc.tokens.append(MarkdownSyntaxToken(kind: .codeBlock, range: nsRange(for: node)))
        for idx in 0 ..< node.childCount {
            guard let child = node.child(at: idx) else { continue }
            if child.nodeType == "fenced_code_block_delimiter" {
                acc.tokens.append(MarkdownSyntaxToken(kind: .codeFenceMarker, range: nsRange(for: child)))
            } else if child.nodeType == "info_string" {
                acc.tokens.append(MarkdownSyntaxToken(kind: .codeFenceInfo, range: nsRange(for: child)))
            }
        }
    }

    private func visitPipeTableBlock(
        _ node: Node, ctx: PassContext, isNested: Bool, skipFolds: Bool, acc: inout PassAccumulator
    ) {
        if ctx.collectTokens { appendTableTokens(from: node, to: &acc.tokens) }
        if let tpr = ctx.tableParseRange {
            acc.tableRegions.append(tableRegion(
                from: node, fragment: ctx.nsFragment, parseRange: tpr, base: ctx.base, isNested: isNested
            ))
        }
        guard ctx.collectFolds else { return }
        for idx in 0 ..< node.childCount {
            if let child = node.child(at: idx) {
                visitTableFolds(child, ctx: ctx, skipFolds: skipFolds, acc: &acc)
            }
        }
    }

    private func visitTableFolds(_ node: Node, ctx: PassContext, skipFolds: Bool, acc: inout PassAccumulator) {
        if node.nodeType == "inline" {
            visitInlineNode(node, ctx: ctx, skipFolds: skipFolds, tokensDisabled: true, acc: &acc)
            return
        }
        for idx in 0 ..< node.childCount {
            if let child = node.child(at: idx) {
                visitTableFolds(child, ctx: ctx, skipFolds: skipFolds, acc: &acc)
            }
        }
    }

    /// Single `inlineParser.parse` call per inline node extracts source tokens, MDX inline HTML,
    /// WYSIWYG fold candidates, and inline image regions together.
    private func visitInlineNode(
        _ node: Node, ctx: PassContext, skipFolds: Bool, tokensDisabled: Bool = false, acc: inout PassAccumulator
    ) {
        let wantTokens = ctx.collectTokens && ctx.parsesInline && !tokensDisabled
        let wantFolds = ctx.collectFolds && !skipFolds
        guard wantTokens || wantFolds else { return }
        let localRange = nsRange(for: node)
        guard localRange.length > 0, NSMaxRange(localRange) <= ctx.nsFragment.length else { return }
        let inlineSource = ctx.nsFragment.substring(with: localRange)
        guard let tree = inlineParser.parse(inlineSource), let root = tree.rootNode else { return }
        let inlineCtx = InlineContext(
            source: inlineSource,
            nsSource: inlineSource as NSString,
            localBase: localRange.location,
            docBase: ctx.base + localRange.location,
            wantTokens: wantTokens,
            wantMDXHTML: wantTokens && ctx.isMDX,
            wantFolds: wantFolds
        )
        visitInlineAST(root, ctx: inlineCtx, acc: &acc)
    }

    private func visitInlineAST(_ node: Node, ctx: InlineContext, acc: inout PassAccumulator) {
        let nodeType = node.nodeType
        if ctx.wantTokens, let kind = Self.inlineTokenKind(for: nodeType) {
            acc.tokens.append(MarkdownSyntaxToken(kind: kind, range: nsRange(for: node, offset: ctx.localBase)))
        }
        let isHTML = nodeType == "html_inline" || nodeType == "html_tag"
        if ctx.wantMDXHTML, isHTML {
            acc.mdxInlineHTMLs.append(nsRange(for: node, offset: ctx.localBase))
        }
        if ctx.wantFolds {
            collectInlineFoldAndImage(node, ctx: ctx, acc: &acc)
        }
        let childCtx = isHTML && ctx.wantMDXHTML ? ctx.withoutMDXHTML() : ctx
        for idx in 0 ..< node.childCount {
            if let child = node.child(at: idx) {
                visitInlineAST(child, ctx: childCtx, acc: &acc)
            }
        }
    }

    private func collectInlineFoldAndImage(_ node: Node, ctx: InlineContext, acc: inout PassAccumulator) {
        if let cand = inlineCandidate(from: node, inlineNS: ctx.nsSource, baseLocation: ctx.docBase),
           acc.seenCandidates.insert(cand).inserted
        {
            acc.candidates.append(cand)
        }
        if let img = inlineImageRegion(from: node, inlineSource: ctx.source, baseLocation: ctx.docBase) {
            acc.imageRegions.append(img)
        }
    }

    private static func inlineTokenKind(for nodeType: String?) -> MarkdownSyntaxToken.Kind? {
        switch nodeType {
        case "code_span": .inlineCode
        case "strong_emphasis": .strong
        case "emphasis": .emphasis
        case "link_text", "image_description", "link_label": .linkText
        case "link_destination", "uri_autolink", "email_autolink": .linkDestination
        default: nil
        }
    }

    private func appendHeadingTokens(from node: Node, to tokens: inout [MarkdownSyntaxToken]) {
        let level = headingLevel(from: node)
        for idx in 0 ..< node.childCount {
            guard let child = node.child(at: idx), let nodeType = child.nodeType else { continue }
            if (nodeType.hasPrefix("atx_h") && nodeType.hasSuffix("_marker")) || nodeType.hasPrefix("setext_h") {
                tokens.append(MarkdownSyntaxToken(kind: .headingMarker, range: nsRange(for: child)))
            }
        }
        if let content = node.child(byFieldName: "heading_content") {
            tokens.append(MarkdownSyntaxToken(kind: .headingText(level: level), range: nsRange(for: content)))
        }
    }

    private func appendYAMLTokens(from node: Node, nsFragment: NSString, to tokens: inout [MarkdownSyntaxToken]) {
        let metaRange = nsRange(for: node)
        guard node.nodeType == "minus_metadata", NSMaxRange(metaRange) <= nsFragment.length else { return }
        let metaText = nsFragment.substring(with: metaRange)
        guard let yamlRange = frontmatterBody(in: metaText),
              let yamlParser = yamlParserForHighlighting(),
              let tree = yamlParser.parse((metaText as NSString).substring(with: yamlRange)),
              let root = tree.rootNode else { return }
        collectYAMLKeys(from: root, baseLocation: metaRange.location + yamlRange.location, to: &tokens)
    }

    private func collectYAMLKeys(from node: Node, baseLocation: Int, to tokens: inout [MarkdownSyntaxToken]) {
        if node.nodeType == "block_mapping_pair", let keyNode = node.child(byFieldName: "key") {
            tokens.append(MarkdownSyntaxToken(
                kind: .frontmatterKey,
                range: nsRange(for: keyNode, offset: baseLocation)
            ))
        }
        for idx in 0 ..< node.childCount {
            if let child = node.child(at: idx) {
                collectYAMLKeys(from: child, baseLocation: baseLocation, to: &tokens)
            }
        }
    }

    private func appendTableTokens(from node: Node, to tokens: inout [MarkdownSyntaxToken]) {
        for idx in 0 ..< node.childCount {
            guard let child = node.child(at: idx) else { continue }
            switch child.nodeType {
            case "pipe_table_header":
                tokens.append(MarkdownSyntaxToken(kind: .tableHeader, range: nsRange(for: child)))
                appendTablePipeTokens(from: child, to: &tokens)
            case "pipe_table_delimiter_row":
                tokens.append(MarkdownSyntaxToken(kind: .tableDelimiter, range: nsRange(for: child)))
            case "pipe_table_row":
                appendTablePipeTokens(from: child, to: &tokens)
            default: continue
            }
        }
    }

    private func appendTablePipeTokens(from row: Node, to tokens: inout [MarkdownSyntaxToken]) {
        for idx in 0 ..< row.childCount {
            if let child = row.child(at: idx), child.nodeType == "|" {
                tokens.append(MarkdownSyntaxToken(kind: .tablePipe, range: nsRange(for: child)))
            }
        }
    }

    func headingLevel(from node: Node) -> Int {
        for idx in 0 ..< node.childCount {
            guard let nodeType = node.child(at: idx)?.nodeType else { continue }
            if nodeType.hasPrefix("atx_h"), let level = nodeType.dropFirst(5).first?.wholeNumberValue {
                return min(max(level, 1), 6)
            }
            if nodeType == "setext_h1_underline" { return 1 }
            if nodeType == "setext_h2_underline" { return 2 }
        }
        return 1
    }

    func frontmatterBody(in metadataText: String) -> NSRange? {
        let text = metadataText as NSString
        let start = NSMaxRange(text.markdownLineRange(containing: 0))
        var end = text.markdownLineRange(containing: text.length - 1).location
        guard end > start else { return nil }
        if text.character(at: end - 1) == 10 { end -= 1 }
        if end > start, text.character(at: end - 1) == 13 { end -= 1 }
        return NSRange(location: start, length: end - start)
    }

    func nsRange(for node: Node, offset: Int = 0) -> NSRange {
        let bytes = node.byteRange
        return NSRange(
            location: Int(bytes.lowerBound / 2) + offset,
            length: Int((bytes.upperBound - bytes.lowerBound) / 2)
        )
    }
}
