import Foundation
import MarkdownCore
import SwiftTreeSitter

extension MarkdownSyntaxParser {
    struct AnalysisRequest {
        let fileKind: FileKind
        var parsesInlineMarkup = true, collectTokens = true, collectFolds = false
        var tableParseRange: WYSIWYGTableParseRange?
        /// Set when the fragment starts above the part asked for: nothing is reported before it.
        var visibleStart: Int?
        var reusesInlineTrees = false
    }

    struct PassOutput {
        /// Where the output begins, moved up in a paragraph or heading that reaches into the visible
        /// part, so its folds are complete.
        var start: Int?
        var tokens: [MarkdownSyntaxToken] = [], candidates: [WYSIWYGFoldCandidate] = []
        var imageRegions: [MarkdownInlineImageRegion] = [], tableRegions: [WYSIWYGTableRegion] = []
    }

    private static let listMarkerTypes: Set<String> = [
        "list_marker_plus", "list_marker_minus", "list_marker_star", "list_marker_dot",
        "list_marker_parenthesis", "task_list_marker_checked", "task_list_marker_unchecked",
    ]
    private static let codeChildKinds: [String: MarkdownSyntaxToken.Kind] = [
        "fenced_code_block_delimiter": .codeFenceMarker, "info_string": .codeFenceInfo,
    ]
    private static let inlineTokenKinds: [String: MarkdownSyntaxToken.Kind] = [
        "code_span": .inlineCode, "strong_emphasis": .strong, "emphasis": .emphasis,
        "link_text": .linkText, "image_description": .linkText, "link_label": .linkText,
        "link_destination": .linkDestination, "uri_autolink": .linkDestination, "email_autolink": .linkDestination,
    ]

    func analyze(fragment: MarkdownParseFragment, request: AnalysisRequest) -> PassOutput {
        guard !fragment.text.isEmpty, let root = parseBlockTree(fragment.text)?.rootNode else { return PassOutput() }
        var pass = AnalysisPass(
            parser: self, nsFragment: fragment.text as NSString, base: fragment.base,
            request: request, frontmatterRangeAtEOF: fragment.frontmatterRangeAtEOF
        )
        if let visibleStart = request.visibleStart {
            let first = visibleStart - fragment.base
            pass.firstInline = inlineStart(above: first, under: root, in: pass.nsFragment)
            pass.firstVisible = request.collectFolds ? pass.firstInline : first
            pass.out.start = fragment.base + pass.firstVisible
        }
        pass.visitBlock(root, isNested: false, skipFolds: false)
        if request.collectTokens, request.fileKind == .mdx {
            appendMDXTokens(
                in: pass.nsFragment, htmlBlocks: pass.mdxHTMLBlocks, inlineHTMLs: pass.mdxInlineHTMLs,
                canParseTSX: request.parsesInlineMarkup, from: pass.firstVisible, to: &pass.out.tokens
            )
        }
        pass.out.tokens = request.collectTokens
            ? fragment.documentTokens(pass.out.tokens, from: pass.firstVisible) : []
        return pass.out
    }

    /// Where the inline parse of the paragraph or heading that holds the line at `offset` begins: at its
    /// first line, or at the first line within `MarkdownBlockStart.maximumInlineContext` units. The rows
    /// of a table need no line above them.
    private func inlineStart(above offset: Int, under root: Node, in text: NSString) -> Int {
        // The line's indentation still belongs to the block above it.
        var first = offset
        while first < text.length, [9, 32].contains(text.character(at: first)) {
            first += 1
        }
        let byte = UInt32(first * 2)
        var start = offset, node = root.descendant(in: byte ..< byte + 2)
        while let current = node {
            if ["paragraph", "atx_heading", "setext_heading"].contains(current.nodeType) {
                start = min(start, text.markdownLineBounds(containing: nsRange(for: current).location).start)
            }
            node = current.parent
        }
        let floor = offset - MarkdownBlockStart.maximumInlineContext
        return start >= floor ? start : min(offset, text.markdownLineBounds(containing: floor - 1).end)
    }

    private struct AnalysisPass {
        let parser: MarkdownSyntaxParser, nsFragment: NSString, base: Int, request: AnalysisRequest
        let frontmatterRangeAtEOF: NSRange?
        /// Blocks that end at or before this fragment offset are context only.
        var firstVisible = 0
        /// Where the inline parse of a block that reaches into the visible part begins.
        var firstInline = 0
        var out = PassOutput(), seenCandidates: Set<WYSIWYGFoldCandidate> = []
        var mdxHTMLBlocks: [NSRange] = [], mdxInlineHTMLs: [NSRange] = []
        var isMDX: Bool {
            request.fileKind == .mdx
        }

        mutating func add(_ kind: MarkdownSyntaxToken.Kind, _ node: Node, offset: Int = 0) {
            out.tokens.append(.init(kind: kind, range: parser.nsRange(for: node, offset: offset)))
        }

        mutating func addCandidate(_ cand: WYSIWYGFoldCandidate?) {
            if let cand, seenCandidates.insert(cand).inserted { out.candidates.append(cand) }
        }

        mutating func visitBlock(_ node: Node, isNested: Bool, skipFolds: Bool) {
            if firstVisible > 0, NSMaxRange(parser.nsRange(for: node)) <= firstVisible { return }
            if visitLeafBlock(node, isNested: isNested, skipFolds: skipFolds) { return }
            let type = node.nodeType ?? ""
            if type == "atx_heading" || type == "setext_heading" {
                if request.collectTokens { appendHeadingTokens(from: node) }
                if request.collectFolds, !skipFolds {
                    addCandidate(parser.headingCandidate(from: node, storage: nsFragment, baseLocation: base))
                }
            } else if request.collectTokens, listMarkerTypes.contains(type) {
                add(.listMarker, node)
            } else if request.collectTokens, type == "block_quote_marker" {
                add(.quoteMarker, node)
            }
            let esm = type == "paragraph" && isMDX && parser.isMDXESMBlock(node, storage: nsFragment)
            let nextSkip = skipFolds || esm, childNested = isNested || !(type == "document" || type == "section")
            node.forEachChild { visitBlock($0, isNested: childNested, skipFolds: nextSkip) }
        }

        private mutating func visitLeafBlock(_ node: Node, isNested: Bool, skipFolds: Bool) -> Bool {
            switch node.nodeType ?? "" {
            case "minus_metadata", "plus_metadata":
                guard request.collectTokens else { return true }
                out.tokens.append(.init(kind: .frontmatter, range: frontmatterRangeAtEOF ?? parser.nsRange(for: node)))
                appendYAMLTokens(from: node)
            case "fenced_code_block", "indented_code_block":
                guard request.collectTokens else { return true }
                add(.codeBlock, node)
                node.forEachChild { child in
                    if let type = child.nodeType, let kind = codeChildKinds[type] { add(kind, child) }
                }
            case "html_block":
                if request.collectTokens, isMDX,
                   request.parsesInlineMarkup { mdxHTMLBlocks.append(parser.nsRange(for: node)) }
            case "pipe_table": visitPipeTable(node, isNested: isNested)
            case "inline": visitInline(node, skipFolds: skipFolds)
            default: return false
            }
            return true
        }

        private mutating func visitPipeTable(_ node: Node, isNested: Bool) {
            if request.collectTokens { appendTableTokens(from: node) }
            if let tpr = request.tableParseRange {
                out.tableRegions.append(parser.tableRegion(
                    from: node, fragment: nsFragment, parseRange: tpr, base: base, isNested: isNested
                ))
            }
        }

        /// Single `inlineParser.parse` call per inline node extracts source tokens, MDX inline HTML,
        /// WYSIWYG fold candidates, and inline image regions together.
        private mutating func visitInline(_ node: Node, skipFolds: Bool) {
            let wantTokens = request.collectTokens && request.parsesInlineMarkup
            let wantFolds = request.collectFolds && !skipFolds
            guard wantTokens || wantFolds else { return }
            var localRange = parser.nsRange(for: node)
            if localRange.location < firstInline {
                localRange = NSRange(firstInline, NSMaxRange(localRange) - firstInline)
            }
            guard localRange.length > 0, NSMaxRange(localRange) <= nsFragment.length else { return }
            let src = nsFragment.substring(with: localRange)
            let tree = request.reusesInlineTrees
                ? parser.inlineTrees.tree(for: src, parsedBy: parser.inlineParser) : parser.inlineParser.parse(src)
            guard let root = tree?.rootNode else { return }
            let inlineNS = src as NSString, localBase = localRange.location, docBase = base + localBase

            func walk(_ cur: Node, wantMDXHTML: Bool) {
                let type = cur.nodeType
                if wantTokens, let type, let kind = inlineTokenKinds[type] { add(kind, cur, offset: localBase) }
                let isHTML = type == "html_inline" || type == "html_tag"
                if wantMDXHTML, isHTML { mdxInlineHTMLs.append(parser.nsRange(for: cur, offset: localBase)) }
                if wantFolds {
                    addCandidate(parser.inlineCandidate(from: cur, inlineNS: inlineNS, baseLocation: docBase))
                    if let img = parser.inlineImageRegion(from: cur, inlineSource: src, baseLocation: docBase) {
                        out.imageRegions.append(img)
                    }
                }
                cur.forEachChild { walk($0, wantMDXHTML: wantMDXHTML && !isHTML) }
            }
            walk(root, wantMDXHTML: wantTokens && isMDX)
        }

        private mutating func appendHeadingTokens(from node: Node) {
            node.forEachChild { child in
                guard let type = child.nodeType else { return }
                if (type.hasPrefix("atx_h") && type.hasSuffix("_marker")) || type.hasPrefix("setext_h") {
                    add(.headingMarker, child)
                }
            }
            if let content = node.child(byFieldName: "heading_content") {
                add(.headingText(level: parser.headingLevel(from: node)), content)
            }
        }

        private mutating func appendYAMLTokens(from node: Node) {
            let metaRange = parser.nsRange(for: node)
            guard node.nodeType == "minus_metadata", NSMaxRange(metaRange) <= nsFragment.length else { return }
            let metaText = nsFragment.substring(with: metaRange)
            guard let yamlRange = parser.frontmatterBody(in: metaText),
                  let yamlParser = parser.yamlParserForHighlighting(),
                  let root = yamlParser.parse((metaText as NSString).substring(with: yamlRange))?.rootNode
            else { return }
            let baseLoc = metaRange.location + yamlRange.location
            var stack = [root]
            while let cur = stack.popLast() {
                if cur.nodeType == "block_mapping_pair", let keyNode = cur.child(byFieldName: "key") {
                    add(.frontmatterKey, keyNode, offset: baseLoc)
                }
                cur.forEachChild { stack.append($0) }
            }
        }

        private mutating func appendTableTokens(from node: Node) {
            node.forEachChild { child in
                switch child.nodeType {
                case "pipe_table_header":
                    add(.tableHeader, child)
                    child.forEachChild { if $0.nodeType == "|" { add(.tablePipe, $0) } }
                case "pipe_table_delimiter_row": add(.tableDelimiter, child)
                case "pipe_table_row": child.forEachChild { if $0.nodeType == "|" { add(.tablePipe, $0) } }
                default: break
                }
            }
        }
    }

    func headingLevel(from node: Node) -> Int {
        for idx in 0 ..< node.childCount {
            guard let type = node.child(at: idx)?.nodeType else { continue }
            if type.hasPrefix("atx_h"),
               let lvl = type.dropFirst(5).first?.wholeNumberValue { return min(max(lvl, 1), 6) }
            if type == "setext_h1_underline" { return 1 }
            if type == "setext_h2_underline" { return 2 }
        }
        return 1
    }

    /// The UTF-16 range between the opening and closing fence lines. Works on UTF-16
    /// units because `String` treats CRLF as one `Character`, which hides the line feed.
    func frontmatterBody(in metadataText: String) -> NSRange? {
        let text = metadataText as NSString
        let start = text.markdownLineBounds(containing: 0).end
        var end = text.markdownLineBounds(containing: text.length - 1).start
        guard end > start else { return nil }
        if text.character(at: end - 1) == 10 { end -= 1 }
        if end > start, text.character(at: end - 1) == 13 { end -= 1 }
        return NSRange(start, end - start)
    }

    func nsRange(for node: Node, offset: Int = 0) -> NSRange {
        let bytes = node.byteRange
        return NSRange(Int(bytes.lowerBound / 2) + offset, Int((bytes.upperBound - bytes.lowerBound) / 2))
    }
}

extension Node {
    func forEachChild(_ body: (Node) -> Void) {
        for idx in 0 ..< childCount {
            if let child = child(at: idx) { body(child) }
        }
    }

    func firstChild(named type: String) -> Node? {
        for idx in 0 ..< childCount {
            if let child = child(at: idx), child.nodeType == type { return child }
        }
        return nil
    }
}
