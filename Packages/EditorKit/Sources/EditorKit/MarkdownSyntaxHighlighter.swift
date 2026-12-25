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

    enum Background: UInt8, Equatable, Sendable {
        case none, code, frontmatter
    }

    var foreground: Foreground = .text
    var background: Background = .none
    var isBold = false
    var isItalic = false
    var headingLevel: UInt8 = 0
    var isUnderlined = false
    var isStrikethrough = false
    var isFoldedDelimiter = false

    func attributes(
        theme: MarkdownSyntaxTheme,
        palette: EditorFontPalette,
        defaultParagraphStyle: NSParagraphStyle?
    ) -> [NSAttributedString.Key: Any] {
        var attrs: [NSAttributedString.Key: Any] = [
            .font: palette.font(bold: isBold, italic: isItalic, headingLevel: Int(headingLevel)),
            .foregroundColor: foregroundColor(in: theme),
        ]
        if background == .code { attrs[.backgroundColor] = theme.codeBackgroundColor }
        if background == .frontmatter { attrs[.backgroundColor] = theme.frontmatterBackgroundColor }
        if isUnderlined { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if isStrikethrough { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if isFoldedDelimiter { attrs[WYSIWYGInlineFoldPresentation.foldedDelimiterAttribute] = true }
        if let defaultParagraphStyle { attrs[.paragraphStyle] = defaultParagraphStyle }
        return attrs
    }

    private func foregroundColor(in theme: MarkdownSyntaxTheme) -> NSColor {
        switch foreground {
        case .text: theme.textColor
        case .muted: theme.mutedColor
        case .heading: theme.headingColor
        case .link: theme.linkColor
        case .code: theme.codeColor
        case .frontmatter: theme.frontmatterColor
        case .listMarker: theme.listMarkerColor
        default: tsxForegroundColor(in: theme)
        }
    }

    private func tsxForegroundColor(in theme: MarkdownSyntaxTheme) -> NSColor {
        switch foreground {
        case .tsxKeyword: theme.tsxKeywordColor
        case .tsxString: theme.tsxStringColor
        case .tsxTag: theme.tsxTagColor
        case .tsxAttribute: theme.tsxAttributeColor
        case .tsxPunctuation: theme.tsxPunctuationColor
        default: theme.textColor
        }
    }
}

struct MarkdownStyleRun: Equatable, Sendable {
    let range: NSRange
    let style: MarkdownHighlightStyle
}

struct MarkdownHighlightResult: Equatable, Sendable {
    let range: NSRange
    let sourceFragment: String
    let runs: [MarkdownStyleRun]
    let theme: MarkdownSyntaxTheme
    let palette: EditorFontPalette
    let foldPlan: WYSIWYGFoldPlan?

    var text: AttributedString {
        let attributed = NSMutableAttributedString(
            string: sourceFragment,
            attributes: [.font: palette.regular, .foregroundColor: theme.textColor]
        )
        for run in runs where NSMaxRange(run.range) <= attributed.length {
            attributed.setAttributes(
                run.style.attributes(theme: theme, palette: palette, defaultParagraphStyle: nil),
                range: run.range
            )
        }
        return AttributedString(attributed)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.range == rhs.range
            && lhs.sourceFragment == rhs.sourceFragment
            && lhs.runs == rhs.runs
            && lhs.foldPlan == rhs.foldPlan
    }
}

/// Parser-backed source styling for Markdown and MDX.
public struct MarkdownSyntaxHighlighter {
    public static let systemMonospacedFontName = "System Monospaced"

    public static var defaultFont: NSFont {
        NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    }

    public static func editorFont(named fontName: String, size: CGFloat) -> NSFont {
        if fontName == systemMonospacedFontName {
            return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        }
        return NSFont(name: fontName, size: size) ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    let theme: MarkdownSyntaxTheme
    let baseFont: NSFont
    let palette: EditorFontPalette

    public init(theme: MarkdownSyntaxTheme = .standard, baseFont: NSFont = MarkdownSyntaxHighlighter.defaultFont) {
        self.theme = theme
        self.baseFont = baseFont
        palette = EditorFontPalette.palette(for: baseFont)
    }

    public func highlight(_ text: String, fileKind: FileKind) -> AttributedString {
        let full = NSRange(location: 0, length: (text as NSString).length)
        let tokens = (try? MarkdownSyntaxParser().tokens(in: text, fileKind: fileKind)) ?? []
        let runs = Self.buildRuns(length: full.length, rangeLocation: 0, tokens: tokens, foldPlan: nil)
        return MarkdownHighlightResult(
            range: full, sourceFragment: text, runs: runs, theme: theme, palette: palette, foldPlan: nil
        ).text
    }

    func highlight(
        _ text: String, fileKind: FileKind, visibleRange: NSRange,
        developmentPresentation: MarkdownEditorDevelopmentPresentation = .source,
        selection: NSRange? = nil
    ) -> MarkdownHighlightResult {
        highlight(
            text, fileKind: fileKind, visibleRange: visibleRange, parser: try? MarkdownSyntaxParser(),
            developmentPresentation: developmentPresentation, selection: selection
        )
    }

    func highlight(
        _ text: String, fileKind: FileKind, visibleRange: NSRange, parser: MarkdownSyntaxParser?,
        developmentPresentation: MarkdownEditorDevelopmentPresentation = .source,
        selection: NSRange? = nil
    ) -> MarkdownHighlightResult {
        guard let parser else {
            let range = Self.surrogateAlignedRange(
                MarkdownSyntaxParser.visibleHighlightRange(in: text, requestedRange: visibleRange),
                in: text as NSString
            )
            let fragment = (text as NSString).substring(with: range)
            let runs = range.length > 0
                ? [MarkdownStyleRun(range: NSRange(location: 0, length: range.length), style: .init())] : []
            return MarkdownHighlightResult(
                range: range, sourceFragment: fragment, runs: runs, theme: theme, palette: palette, foldPlan: nil
            )
        }
        let foldEnabled = developmentPresentation.enablesInlineFoldReveal
        let visiblePlan = foldEnabled ? parser.visibleTokensAndFoldPlan(
            in: text, fileKind: fileKind, visibleRange: visibleRange,
            selection: selection ?? NSRange(location: 0, length: 0),
            linkFoldingEnabled: developmentPresentation.enablesLinkFolding
        ) : nil
        let nsText = text as NSString
        let rawRange = visiblePlan?.visibleRange
            ?? MarkdownSyntaxParser.visibleHighlightRange(in: text, requestedRange: visibleRange)
        let range = Self.surrogateAlignedRange(rawRange, in: nsText)
        let fragment = range.length > 0 ? nsText.substring(with: range) : ""
        let absoluteTokens = visiblePlan?.tokens
            ?? parser.tokens(in: text, fileKind: fileKind, expandedVisibleRange: range)
        let foldPlan = visiblePlan?.foldPlan
        let runs = Self.buildRuns(
            length: range.length, rangeLocation: range.location, tokens: absoluteTokens, foldPlan: foldPlan
        )
        return MarkdownHighlightResult(
            range: range, sourceFragment: fragment, runs: runs,
            theme: theme, palette: palette, foldPlan: foldPlan
        )
    }

    /// Clips every token to `[rangeLocation, rangeLocation + length)` and composes overlapping traits.
    static func buildRuns(
        length: Int, rangeLocation: Int, tokens: [MarkdownSyntaxToken], foldPlan: WYSIWYGFoldPlan?
    ) -> [MarkdownStyleRun] {
        guard length > 0 else { return [] }
        let visibleRange = NSRange(location: rangeLocation, length: length)
        var runs = [MarkdownStyleRun(range: NSRange(location: 0, length: length), style: MarkdownHighlightStyle())]
        for token in tokens {
            guard token.range.location != NSNotFound, token.range.location >= 0,
                  token.range.length > 0 else { continue }
            let clipped = NSIntersectionRange(token.range, visibleRange)
            guard clipped.length > 0 else { continue }
            let local = NSRange(location: clipped.location - rangeLocation, length: clipped.length)
            applyMutation(in: local, to: &runs) { applyToken(token.kind, to: &$0) }
        }
        if let foldPlan { applyFoldPlan(foldPlan, visibleRange: visibleRange, to: &runs) }
        return runs
    }

    private static func applyFoldPlan(
        _ foldPlan: WYSIWYGFoldPlan, visibleRange: NSRange, to runs: inout [MarkdownStyleRun]
    ) {
        let origin = visibleRange.location
        for region in foldPlan.regions
            where WYSIWYGInlineFoldPresentation.includes(region.kind, linkFoldingEnabled: foldPlan.linkFoldingEnabled)
        {
            let content = NSIntersectionRange(region.contentRange, visibleRange)
            if content.length > 0 {
                let local = NSRange(location: content.location - origin, length: content.length)
                if region.kind == .strikethrough {
                    applyMutation(in: local, to: &runs) { $0.isStrikethrough = true }
                } else if region.kind == .inlineCode {
                    applyMutation(in: local, to: &runs) {
                        $0.foreground = .code; $0.background = .code
                        $0.isBold = false; $0.isItalic = false; $0.headingLevel = 0
                    }
                }
            }
            guard !region.isRevealed else { continue }
            for foldRange in region.foldRanges {
                let clipped = NSIntersectionRange(foldRange, visibleRange)
                guard clipped.length > 0 else { continue }
                let local = NSRange(location: clipped.location - origin, length: clipped.length)
                applyMutation(in: local, to: &runs) { $0.isFoldedDelimiter = true }
            }
        }
    }

    private static func applyToken(_ kind: MarkdownSyntaxToken.Kind, to style: inout MarkdownHighlightStyle) {
        switch kind {
        case .frontmatter:
            style.foreground = .frontmatter; style.background = .frontmatter
            resetTypography(&style)
        case .frontmatterKey:
            style.foreground = .frontmatter; setBoldOnly(&style)
        case .headingMarker:
            style.foreground = .muted; setBoldOnly(&style)
        case let .headingText(level):
            style.foreground = .heading; style.isBold = true; style.headingLevel = UInt8(min(max(level, 1), 6))
        case .codeBlock, .inlineCode, .mdxSource:
            style.foreground = .code; style.background = .code; resetTypography(&style)
        case .codeFenceMarker:
            style.foreground = .muted; resetTypography(&style)
        case .codeFenceInfo:
            style.foreground = .code; setBoldOnly(&style)
        case .listMarker, .quoteMarker:
            style.foreground = .listMarker; setBoldOnly(&style)
        case .tableHeader:
            setBoldOnly(&style)
        default:
            applyInlineOrTSXToken(kind, to: &style)
        }
    }

    private static func applyInlineOrTSXToken(_ kind: MarkdownSyntaxToken.Kind,
                                              to style: inout MarkdownHighlightStyle)
    {
        switch kind {
        case .tableDelimiter, .tablePipe, .linkDestination: style.foreground = .muted
        case .strong: style.isBold = true
        case .emphasis: style.isItalic = true
        case .linkText: style.foreground = .link; style.isUnderlined = true
        case .tsxKeyword: style.foreground = .tsxKeyword; setBoldOnly(&style)
        case .tsxString: style.foreground = .tsxString
        case .tsxTag: style.foreground = .tsxTag; setBoldOnly(&style)
        case .tsxAttribute: style.foreground = .tsxAttribute
        case .tsxPunctuation: style.foreground = .tsxPunctuation
        default: break
        }
    }

    private static func resetTypography(_ style: inout MarkdownHighlightStyle) {
        style.isBold = false; style.isItalic = false; style.headingLevel = 0
    }

    private static func setBoldOnly(_ style: inout MarkdownHighlightStyle) {
        style.isBold = true; style.isItalic = false; style.headingLevel = 0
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

        var replacement: [MarkdownStyleRun] = []
        replacement.reserveCapacity((endIdx - lo) + 2)
        for index in lo ..< endIdx {
            let run = runs[index]
            let rStart = run.range.location, rEnd = NSMaxRange(run.range)
            if rStart < tStart {
                replacement.append(.init(range: NSRange(location: rStart, length: tStart - rStart), style: run.style))
            }
            let midStart = max(rStart, tStart), midEnd = min(rEnd, tEnd)
            var style = run.style
            mutate(&style)
            let midRun = MarkdownStyleRun(range: NSRange(location: midStart, length: midEnd - midStart), style: style)
            if let prev = replacement.last, prev.style == midRun.style {
                replacement[replacement.count - 1] = .init(
                    range: NSRange(
                        location: prev.range.location,
                        length: NSMaxRange(midRun.range) - prev.range.location
                    ),
                    style: prev.style
                )
            } else {
                replacement.append(midRun)
            }
            if rEnd > tEnd {
                replacement.append(.init(range: NSRange(location: tEnd, length: rEnd - tEnd), style: run.style))
            }
        }
        runs.replaceSubrange(lo ..< endIdx, with: replacement)
    }

    static func surrogateAlignedRange(_ range: NSRange, in text: NSString) -> NSRange {
        let clamped = range.clamped(toLength: text.length)
        guard clamped.length > 0 else { return clamped }
        var start = clamped.location, end = NSMaxRange(clamped)
        if start > 0, UTF16.isTrailSurrogate(text.character(at: start)),
           UTF16.isLeadSurrogate(text.character(at: start - 1))
        {
            start -= 1
        }
        if end < text.length, UTF16.isTrailSurrogate(text.character(at: end)),
           UTF16.isLeadSurrogate(text.character(at: end - 1))
        {
            end += 1
        }
        return NSRange(location: start, length: max(0, end - start))
    }
}
