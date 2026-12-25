import AppKit
import Foundation
import MarkdownCore
import os
import SyntaxKit

/// Pre-resolved font variants for one `(fontName, pointSize)` so highlighting never runs
/// CoreText `NSFontDescriptor` lookups per token.
final class EditorFontPalette: @unchecked Sendable {
    let regular: NSFont
    let bold: NSFont
    let italic: NSFont
    let boldItalic: NSFont
    /// Indexed by `level - 1` (0...5) for H1...H6.
    private let headings: [NSFont]
    private let italicHeadings: [NSFont]

    private struct CacheKey: Hashable {
        let fontName: String
        let sizeMilliPoints: Int
    }

    private static let cache = OSAllocatedUnfairLock(initialState: [CacheKey: EditorFontPalette]())

    static func palette(for baseFont: NSFont) -> EditorFontPalette {
        let key = CacheKey(fontName: baseFont.fontName, sizeMilliPoints: Int((baseFont.pointSize * 1000).rounded()))
        if let cached = cache.withLock({ $0[key] }) { return cached }
        let created = EditorFontPalette(baseFont: baseFont)
        cache.withLock { map in
            if map.count > 32 { map.removeAll() }
            map[key] = created
        }
        return created
    }

    init(baseFont: NSFont) {
        regular = baseFont
        bold = Self.deriveBold(baseFont, size: baseFont.pointSize, italic: false)
        italic = Self.addingTraits(.italic, to: baseFont)
        boldItalic = Self.deriveBold(baseFont, size: baseFont.pointSize, italic: true)
        headings = (1 ... 6).map { level in
            Self.deriveBold(baseFont, size: baseFont.pointSize + CGFloat(7 - level), italic: false)
        }
        italicHeadings = (1 ... 6).map { level in
            Self.deriveBold(baseFont, size: baseFont.pointSize + CGFloat(7 - level), italic: true)
        }
    }

    func font(bold isBold: Bool, italic isItalic: Bool, headingLevel: Int) -> NSFont {
        if headingLevel >= 1, headingLevel <= 6 {
            return isItalic ? italicHeadings[headingLevel - 1] : headings[headingLevel - 1]
        }
        switch (isBold, isItalic) {
        case (false, false): return regular
        case (true, false): return bold
        case (false, true): return italic
        case (true, true): return boldItalic
        }
    }

    /// Thread-safe, CJK-PingFang-cascading bold derivation (used by highlighter and tables).
    static func boldFont(for font: NSFont) -> NSFont {
        let isItalic = font.fontDescriptor.symbolicTraits.contains(.italic)
        return deriveBold(font, size: font.pointSize, italic: isItalic)
    }

    private static func deriveBold(_ font: NSFont, size: CGFloat, italic: Bool) -> NSFont {
        if !font.fontName.hasPrefix("."), let family = font.familyName {
            var traits: NSFontDescriptor.SymbolicTraits = [.bold]
            if italic { traits.insert(.italic) }
            let descriptor = NSFontDescriptor(fontAttributes: [.family: family]).withSymbolicTraits(traits)
            if let candidate = NSFont(descriptor: descriptor, size: size),
               candidate.familyName == family,
               candidate.fontDescriptor.symbolicTraits.contains(.bold)
            {
                return candidate
            }
        }
        let systemBold = NSFont.monospacedSystemFont(ofSize: size, weight: .bold)
        return italic ? addingTraits(.italic, to: systemBold) : systemBold
    }

    private static func addingTraits(_ traits: NSFontDescriptor.SymbolicTraits, to font: NSFont) -> NSFont {
        let merged = font.fontDescriptor.symbolicTraits.union(traits)
        return NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(merged), size: font.pointSize) ?? font
    }
}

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
    /// 0 = normal body size, 1...6 = H1...H6 heading size.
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
        switch background {
        case .none: break
        case .code: attrs[.backgroundColor] = theme.codeBackgroundColor
        case .frontmatter: attrs[.backgroundColor] = theme.frontmatterBackgroundColor
        }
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
        case .tsxKeyword: theme.tsxKeywordColor
        case .tsxString: theme.tsxStringColor
        case .tsxTag: theme.tsxTagColor
        case .tsxAttribute: theme.tsxAttributeColor
        case .tsxPunctuation: theme.tsxPunctuationColor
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

    /// Lazily constructs an `AttributedString` only for callers/tests inspecting `.text`.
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

actor MarkdownHighlightService {
    private let parser: MarkdownSyntaxParser?
    private var cachedCustomTheme: (document: CustomThemeDocument, fallback: MarkdownEditorTheme, theme: MarkdownSyntaxTheme)?

    init() { parser = try? MarkdownSyntaxParser() }

    func highlight(
        _ text: String,
        fileKind: FileKind,
        visibleRange: NSRange,
        theme: MarkdownEditorTheme,
        customTheme: CustomThemeDocument? = nil,
        fontName: String,
        fontSize: CGFloat,
        developmentPresentation: MarkdownEditorDevelopmentPresentation = .source,
        selection: NSRange? = nil
    ) -> MarkdownHighlightResult {
        let resolvedTheme = syntaxTheme(for: customTheme, fallback: theme)
        let highlighter = MarkdownSyntaxHighlighter(
            theme: resolvedTheme,
            baseFont: MarkdownSyntaxHighlighter.editorFont(named: fontName, size: fontSize)
        )
        return highlighter.highlight(
            text, fileKind: fileKind, visibleRange: visibleRange, parser: parser,
            developmentPresentation: developmentPresentation, selection: selection
        )
    }

    private func syntaxTheme(for document: CustomThemeDocument?, fallback: MarkdownEditorTheme) -> MarkdownSyntaxTheme {
        guard let document else { return .builtIn(fallback) }
        if let cached = cachedCustomTheme, cached.document == document, cached.fallback == fallback {
            return cached.theme
        }
        let resolved = MarkdownSyntaxTheme.resolving(document, builtIn: fallback)
        cachedCustomTheme = (document, fallback, resolved)
        return resolved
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
            let runs = range.length > 0 ? [MarkdownStyleRun(range: NSRange(location: 0, length: range.length), style: .init())] : []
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
            length: range.length, rangeLocation: range.location,
            tokens: absoluteTokens, foldPlan: foldPlan
        )
        return MarkdownHighlightResult(
            range: range, sourceFragment: fragment, runs: runs,
            theme: theme, palette: palette, foldPlan: foldPlan
        )
    }

    /// Clips every token to `[rangeLocation, rangeLocation + length)` (preventing negative-location
    /// crashes and dropped viewport-straddling tokens) and composes overlapping traits (e.g. bold+italic).
    static func buildRuns(
        length: Int,
        rangeLocation: Int,
        tokens: [MarkdownSyntaxToken],
        foldPlan: WYSIWYGFoldPlan?
    ) -> [MarkdownStyleRun] {
        guard length > 0 else { return [] }
        let visibleRange = NSRange(location: rangeLocation, length: length)
        var runs = [MarkdownStyleRun(range: NSRange(location: 0, length: length), style: MarkdownHighlightStyle())]

        for token in tokens {
            guard token.range.location != NSNotFound, token.range.location >= 0, token.range.length > 0 else { continue }
            let clipped = NSIntersectionRange(token.range, visibleRange)
            guard clipped.length > 0 else { continue }
            let local = NSRange(location: clipped.location - rangeLocation, length: clipped.length)
            applyMutation(in: local, to: &runs) { style in applyToken(token.kind, to: &style) }
        }

        if let foldPlan {
            for region in foldPlan.regions
                where WYSIWYGInlineFoldPresentation.includes(region.kind, linkFoldingEnabled: foldPlan.linkFoldingEnabled)
            {
                let contentClipped = NSIntersectionRange(region.contentRange, visibleRange)
                if contentClipped.length > 0 {
                    let local = NSRange(location: contentClipped.location - rangeLocation, length: contentClipped.length)
                    switch region.kind {
                    case .strikethrough:
                        applyMutation(in: local, to: &runs) { $0.isStrikethrough = true }
                    case .inlineCode:
                        applyMutation(in: local, to: &runs) {
                            $0.foreground = .code; $0.background = .code
                            $0.isBold = false; $0.isItalic = false; $0.headingLevel = 0
                        }
                    case .heading, .strong, .emphasis, .link:
                        break
                    }
                }
                if !region.isRevealed {
                    for foldRange in region.foldRanges {
                        let clipped = NSIntersectionRange(foldRange, visibleRange)
                        guard clipped.length > 0 else { continue }
                        let local = NSRange(location: clipped.location - rangeLocation, length: clipped.length)
                        applyMutation(in: local, to: &runs) { $0.isFoldedDelimiter = true }
                    }
                }
            }
        }
        return runs
    }

    private static func applyToken(_ kind: MarkdownSyntaxToken.Kind, to style: inout MarkdownHighlightStyle) {
        switch kind {
        case .frontmatter:
            style.foreground = .frontmatter; style.background = .frontmatter
            style.isBold = false; style.isItalic = false; style.headingLevel = 0
        case .frontmatterKey:
            style.foreground = .frontmatter; style.isBold = true; style.isItalic = false; style.headingLevel = 0
        case .headingMarker:
            style.foreground = .muted; style.isBold = true; style.isItalic = false; style.headingLevel = 0
        case let .headingText(level):
            style.foreground = .heading; style.isBold = true
            style.headingLevel = UInt8(min(max(level, 1), 6))
        case .codeBlock, .inlineCode, .mdxSource:
            style.foreground = .code; style.background = .code
            style.isBold = false; style.isItalic = false; style.headingLevel = 0
        case .codeFenceMarker:
            style.foreground = .muted; style.isBold = false; style.isItalic = false; style.headingLevel = 0
        case .codeFenceInfo:
            style.foreground = .code; style.isBold = true; style.isItalic = false; style.headingLevel = 0
        case .listMarker, .quoteMarker:
            style.foreground = .listMarker; style.isBold = true; style.isItalic = false; style.headingLevel = 0
        case .tableHeader:
            style.isBold = true; style.isItalic = false; style.headingLevel = 0
        case .tableDelimiter, .tablePipe, .linkDestination:
            style.foreground = .muted
        case .strong:
            style.isBold = true
        case .emphasis:
            style.isItalic = true
        case .linkText:
            style.foreground = .link; style.isUnderlined = true
        case .tsxKeyword:
            style.foreground = .tsxKeyword; style.isBold = true; style.isItalic = false; style.headingLevel = 0
        case .tsxString:
            style.foreground = .tsxString
        case .tsxTag:
            style.foreground = .tsxTag; style.isBold = true; style.isItalic = false; style.headingLevel = 0
        case .tsxAttribute:
            style.foreground = .tsxAttribute
        case .tsxPunctuation:
            style.foreground = .tsxPunctuation
        }
    }

    /// Splits only the overlapping runs in O(log R + k) using binary search and merges adjacent equals.
    private static func applyMutation(
        in target: NSRange,
        to runs: inout [MarkdownStyleRun],
        mutate: (inout MarkdownHighlightStyle) -> Void
    ) {
        let tStart = target.location, tEnd = NSMaxRange(target)
        var lo = 0, hi = runs.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if NSMaxRange(runs[mid].range) <= tStart { lo = mid + 1 } else { hi = mid }
        }
        var endIdx = lo
        while endIdx < runs.count, runs[endIdx].range.location < tEnd { endIdx += 1 }
        guard lo < endIdx else { return }

        var replacement: [MarkdownStyleRun] = []
        replacement.reserveCapacity((endIdx - lo) + 2)
        for index in lo ..< endIdx {
            let run = runs[index]
            let rStart = run.range.location, rEnd = NSMaxRange(run.range)
            if rStart < tStart {
                replacement.append(MarkdownStyleRun(
                    range: NSRange(location: rStart, length: tStart - rStart), style: run.style
                ))
            }
            let midStart = max(rStart, tStart), midEnd = min(rEnd, tEnd)
            var style = run.style
            mutate(&style)
            let midRun = MarkdownStyleRun(range: NSRange(location: midStart, length: midEnd - midStart), style: style)
            if let prev = replacement.last, prev.style == midRun.style {
                replacement[replacement.count - 1] = MarkdownStyleRun(
                    range: NSRange(location: prev.range.location, length: NSMaxRange(midRun.range) - prev.range.location),
                    style: prev.style
                )
            } else {
                replacement.append(midRun)
            }
            if rEnd > tEnd {
                replacement.append(MarkdownStyleRun(
                    range: NSRange(location: tEnd, length: rEnd - tEnd), style: run.style
                ))
            }
        }
        runs.replaceSubrange(lo ..< endIdx, with: replacement)
    }

    /// Ensures slice boundaries never split a UTF-16 surrogate pair.
    static func surrogateAlignedRange(_ range: NSRange, in text: NSString) -> NSRange {
        let clamped = range.clamped(toLength: text.length)
        guard clamped.length > 0 else { return clamped }
        var start = clamped.location
        var end = NSMaxRange(clamped)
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
