import AppKit
import Foundation
import MarkdownCore
import SyntaxKit

/// Compact, `Sendable`, zero-bridge visual run inside a highlighted fragment.
struct MarkdownHighlightStyle: Equatable, Sendable {
    enum Foreground: UInt8, Equatable, Sendable {
        case text, muted, heading, link, code, frontmatter, listMarker
        case tsxKeyword, tsxString, tsxTag, tsxAttribute, tsxPunctuation
    }

    enum Background: UInt8, Equatable, Sendable { case none, code, frontmatter }

    private static let fgPaths: [Foreground: KeyPath<MarkdownSyntaxTheme, NSColor> & Sendable] = [
        .text: \.textColor, .muted: \.mutedColor, .heading: \.headingColor, .link: \.linkColor,
        .code: \.codeColor, .frontmatter: \.frontmatterColor, .listMarker: \.listMarkerColor,
        .tsxKeyword: \.tsxKeywordColor, .tsxString: \.tsxStringColor, .tsxTag: \.tsxTagColor,
        .tsxAttribute: \.tsxAttributeColor, .tsxPunctuation: \.tsxPunctuationColor,
    ]

    var foreground: Foreground = .text, background: Background = .none
    var isBold = false, isItalic = false, headingLevel: UInt8 = 0
    var isUnderlined = false, isStrikethrough = false, isFoldedDelimiter = false

    func attributes(
        theme: MarkdownSyntaxTheme, palette: EditorFontPalette, defaultParagraphStyle: NSParagraphStyle?
    ) -> [NSAttributedString.Key: Any] {
        var attrs: [NSAttributedString.Key: Any] = [
            .font: palette.font(bold: isBold, italic: isItalic, headingLevel: Int(headingLevel)),
            .foregroundColor: Self.fgPaths[foreground].map { theme[keyPath: $0] } ?? theme.textColor,
        ]
        if background == .code { attrs[.backgroundColor] = theme.codeBackgroundColor }
        if background == .frontmatter { attrs[.backgroundColor] = theme.frontmatterBackgroundColor }
        if isUnderlined { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if isStrikethrough { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if isFoldedDelimiter { attrs[WYSIWYGInlineFoldPresentation.foldedDelimiterAttribute] = true }
        if let defaultParagraphStyle { attrs[.paragraphStyle] = defaultParagraphStyle }
        return attrs
    }
}

struct MarkdownStyleRun: Equatable, Sendable { let range: NSRange, style: MarkdownHighlightStyle }

struct MarkdownHighlightResult: Equatable, Sendable {
    let range: NSRange, sourceFragment: String, runs: [MarkdownStyleRun]
    let theme: MarkdownSyntaxTheme, palette: EditorFontPalette, foldPlan: WYSIWYGFoldPlan?

    var text: AttributedString {
        let attr = NSMutableAttributedString(
            string: sourceFragment, attributes: [.font: palette.regular, .foregroundColor: theme.textColor]
        )
        for run in runs where NSMaxRange(run.range) <= attr.length {
            let attrs = run.style.attributes(theme: theme, palette: palette, defaultParagraphStyle: nil)
            attr.setAttributes(attrs, range: run.range)
        }
        return AttributedString(attr)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.range == rhs.range && lhs.sourceFragment == rhs.sourceFragment
            && lhs.runs == rhs.runs && lhs.foldPlan == rhs.foldPlan
    }
}

/// Parser-backed source styling for Markdown and MDX.
public struct MarkdownSyntaxHighlighter {
    public static let systemMonospacedFontName = "System Monospaced"
    public static var defaultFont: NSFont {
        NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    }

    public static func editorFont(named fontName: String, size: CGFloat) -> NSFont {
        (fontName == systemMonospacedFontName ? nil : NSFont(name: fontName, size: size))
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    let theme: MarkdownSyntaxTheme, baseFont: NSFont, palette: EditorFontPalette

    public init(theme: MarkdownSyntaxTheme = .standard, baseFont: NSFont = MarkdownSyntaxHighlighter.defaultFont) {
        self.theme = theme
        self.baseFont = baseFont
        palette = EditorFontPalette.palette(for: baseFont)
    }

    public func highlight(_ text: String, fileKind: FileKind) -> AttributedString {
        let full = NSRange(0, (text as NSString).length)
        let tokens = (try? MarkdownSyntaxParser().tokens(in: text, fileKind: fileKind)) ?? []
        let runs = Self.buildRuns(length: full.length, rangeLocation: 0, tokens: tokens, foldPlan: nil)
        return MarkdownHighlightResult(
            range: full, sourceFragment: text, runs: runs, theme: theme, palette: palette, foldPlan: nil
        ).text
    }

    func highlight(
        _ text: String, fileKind: FileKind, visibleRange: NSRange,
        parser: MarkdownSyntaxParser? = try? MarkdownSyntaxParser(),
        developmentPresentation: MarkdownEditorDevelopmentPresentation = .source, selection: NSRange? = nil
    ) -> MarkdownHighlightResult {
        let nsText = text as NSString
        guard let parser else {
            let vis = MarkdownSyntaxParser.visibleHighlightRange(in: text, requestedRange: visibleRange)
            let range = Self.surrogateAlignedRange(vis, in: nsText)
            let runs = range.length > 0 ? [MarkdownStyleRun(range: NSRange(0, range.length), style: .init())] : []
            return .init(
                range: range, sourceFragment: nsText.substring(with: range),
                runs: runs, theme: theme, palette: palette, foldPlan: nil
            )
        }
        let plan = developmentPresentation.enablesInlineFoldReveal ? parser.visibleTokensAndFoldPlan(
            in: text, fileKind: fileKind, visibleRange: visibleRange, selection: selection ?? NSRange(0, 0),
            linkFoldingEnabled: developmentPresentation.enablesLinkFolding
        ) : nil
        let vis = plan?.visibleRange ?? MarkdownSyntaxParser.visibleHighlightRange(
            in: text,
            requestedRange: visibleRange
        )
        let range = Self.surrogateAlignedRange(vis, in: nsText)
        let tokens = plan?.tokens ?? parser.tokens(in: text, fileKind: fileKind, expandedVisibleRange: range)
        let fold = plan?.foldPlan
        let runs = Self.buildRuns(length: range.length, rangeLocation: range.location, tokens: tokens, foldPlan: fold)
        let frag = range.length > 0 ? nsText.substring(with: range) : ""
        return .init(
            range: range, sourceFragment: frag, runs: runs, theme: theme, palette: palette, foldPlan: fold
        )
    }

    /// Clips every token to `[rangeLocation, rangeLocation + length)` and composes overlapping traits.
    static func buildRuns(
        length: Int, rangeLocation: Int, tokens: [MarkdownSyntaxToken], foldPlan: WYSIWYGFoldPlan?
    ) -> [MarkdownStyleRun] {
        guard length > 0 else { return [] }
        let vis = NSRange(rangeLocation, length)
        var runs = [MarkdownStyleRun(range: NSRange(0, length), style: MarkdownHighlightStyle())]
        for token in tokens where token.range.length > 0 && token.range.fits(inUTF16Length: .max) {
            let clip = NSIntersectionRange(token.range, vis)
            if clip.length > 0 {
                applyMutation(in: clip.offset(by: -rangeLocation), to: &runs) { applyToken(token.kind, to: &$0) }
            }
        }
        if let foldPlan { applyFoldPlan(foldPlan, visibleRange: vis, to: &runs) }
        return runs
    }

    private static func applyFoldPlan(
        _ foldPlan: WYSIWYGFoldPlan, visibleRange: NSRange, to runs: inout [MarkdownStyleRun]
    ) {
        let origin = visibleRange.location
        for reg in foldPlan.regions
            where WYSIWYGInlineFoldPresentation.includes(reg.kind, linkFoldingEnabled: foldPlan.linkFoldingEnabled)
        {
            let content = NSIntersectionRange(reg.contentRange, visibleRange)
            if content.length > 0 {
                let local = content.offset(by: -origin)
                if reg.kind == .strikethrough {
                    applyMutation(in: local, to: &runs) { $0.isStrikethrough = true }
                } else if reg.kind == .inlineCode {
                    applyMutation(in: local, to: &runs) {
                        $0.foreground = .code
                        $0.background = .code
                        setTypo(&$0, bold: false)
                    }
                }
            }
            guard !reg.isRevealed else { continue }
            for fold in reg.foldRanges {
                let clip = NSIntersectionRange(fold, visibleRange)
                if clip.length > 0 {
                    applyMutation(in: clip.offset(by: -origin), to: &runs) { $0.isFoldedDelimiter = true }
                }
            }
        }
    }

    private static func applyToken(_ kind: MarkdownSyntaxToken.Kind, to style: inout MarkdownHighlightStyle) {
        switch kind {
        case .frontmatter:
            style.foreground = .frontmatter
            style.background = .frontmatter
            setTypo(&style, bold: false)
        case .frontmatterKey:
            style.foreground = .frontmatter
            setTypo(&style, bold: true)
        case .headingMarker:
            style.foreground = .muted
            setTypo(&style, bold: true)
        case let .headingText(lvl):
            style.foreground = .heading
            style.isBold = true
            style.headingLevel = UInt8(min(max(lvl, 1), 6))
        case .codeBlock, .inlineCode, .mdxSource:
            style.foreground = .code
            style.background = .code
            setTypo(&style, bold: false)
        case .codeFenceMarker:
            style.foreground = .muted
            setTypo(&style, bold: false)
        case .codeFenceInfo:
            style.foreground = .code
            setTypo(&style, bold: true)
        case .listMarker, .quoteMarker:
            style.foreground = .listMarker
            setTypo(&style, bold: true)
        case .tableHeader: setTypo(&style, bold: true)
        default: applyInlineToken(kind, to: &style)
        }
    }

    private static func applyInlineToken(_ kind: MarkdownSyntaxToken.Kind, to style: inout MarkdownHighlightStyle) {
        switch kind {
        case .tableDelimiter, .tablePipe, .linkDestination: style.foreground = .muted
        case .strong: style.isBold = true
        case .emphasis: style.isItalic = true
        case .linkText:
            style.foreground = .link
            style.isUnderlined = true
        case .tsxKeyword:
            style.foreground = .tsxKeyword
            setTypo(&style, bold: true)
        case .tsxString: style.foreground = .tsxString
        case .tsxTag:
            style.foreground = .tsxTag
            setTypo(&style, bold: true)
        case .tsxAttribute: style.foreground = .tsxAttribute
        case .tsxPunctuation: style.foreground = .tsxPunctuation
        default: break
        }
    }

    private static func setTypo(_ style: inout MarkdownHighlightStyle, bold: Bool) {
        style.isBold = bold
        style.isItalic = false
        style.headingLevel = 0
    }

    /// Splits only overlapping runs in O(log R + k) using binary search and merges adjacent equals.
    private static func applyMutation(
        in target: NSRange, to runs: inout [MarkdownStyleRun], mutate: (inout MarkdownHighlightStyle) -> Void
    ) {
        let tStart = target.location, tEnd = NSMaxRange(target)
        var lo = 0, hi = runs.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if NSMaxRange(runs[mid].range) <= tStart { lo = mid + 1 } else { hi = mid }
        }
        var endIdx = lo
        while endIdx < runs.count, runs[endIdx].range.location < tEnd {
            endIdx += 1
        }
        guard lo < endIdx else { return }
        var rep: [MarkdownStyleRun] = []
        rep.reserveCapacity((endIdx - lo) + 2)
        for idx in lo ..< endIdx {
            let run = runs[idx], rStart = run.range.location, rEnd = NSMaxRange(run.range)
            if rStart < tStart { rep.append(.init(range: NSRange(rStart, tStart - rStart), style: run.style)) }
            let midLo = max(rStart, tStart), midHi = min(rEnd, tEnd)
            var style = run.style
            mutate(&style)
            let mid = MarkdownStyleRun(range: NSRange(midLo, midHi - midLo), style: style)
            if let prev = rep.last, prev.style == mid.style {
                let merged = NSRange(prev.range.location, midHi - prev.range.location)
                rep[rep.count - 1] = .init(range: merged, style: prev.style)
            } else { rep.append(mid) }
            if rEnd > tEnd { rep.append(.init(range: NSRange(tEnd, rEnd - tEnd), style: run.style)) }
        }
        runs.replaceSubrange(lo ..< endIdx, with: rep)
    }

    static func surrogateAlignedRange(_ range: NSRange, in text: NSString) -> NSRange {
        let clamped = range.clamped(toLength: text.length)
        guard clamped.length > 0 else { return clamped }
        var start = clamped.location, end = NSMaxRange(clamped)
        if start > 0, UTF16.isTrailSurrogate(text.character(at: start)),
           UTF16.isLeadSurrogate(text.character(at: start - 1)) { start -= 1 }
        if end < text.length, UTF16.isTrailSurrogate(text.character(at: end)),
           UTF16.isLeadSurrogate(text.character(at: end - 1)) { end += 1 }
        return NSRange(start, max(0, end - start))
    }
}
