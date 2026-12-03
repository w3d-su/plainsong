import AppKit
import Foundation
import MarkdownCore
import SyntaxKit

struct MarkdownHighlightResult: Equatable, Sendable {
    let range: NSRange
    let text: AttributedString
    let foldPlan: WYSIWYGFoldPlan?

    init(range: NSRange, text: AttributedString, foldPlan: WYSIWYGFoldPlan? = nil) {
        self.range = range
        self.text = text
        self.foldPlan = foldPlan
    }
}

actor MarkdownHighlightService {
    private let parser: MarkdownSyntaxParser?
    private var cachedCustomTheme: CachedCustomSyntaxTheme?
    private var cachedPresetTheme: CachedPresetSyntaxTheme?

    init() {
        parser = try? MarkdownSyntaxParser()
    }

    func highlight(
        _ text: String,
        fileKind: FileKind,
        visibleRange: NSRange,
        theme: MarkdownEditorTheme,
        customTheme: CustomThemeDocument? = nil,
        syntaxPresetOverride: MarkdownEditorStylePreset? = nil,
        fontName: String,
        fontSize: CGFloat,
        developmentPresentation: MarkdownEditorDevelopmentPresentation = .source,
        selection: NSRange? = nil
    ) -> MarkdownHighlightResult {
        let syntaxTheme = syntaxTheme(
            for: customTheme,
            presetOverride: syntaxPresetOverride,
            fallback: theme
        )
        let highlighter = MarkdownSyntaxHighlighter(
            theme: syntaxTheme,
            baseFont: MarkdownSyntaxHighlighter.editorFont(named: fontName, size: fontSize)
        )
        return highlighter.highlight(
            text,
            fileKind: fileKind,
            visibleRange: visibleRange,
            parser: parser,
            developmentPresentation: developmentPresentation,
            selection: selection
        )
    }

    private func syntaxTheme(
        for document: CustomThemeDocument?,
        presetOverride: MarkdownEditorStylePreset?,
        fallback: MarkdownEditorTheme
    ) -> MarkdownSyntaxTheme {
        if let presetOverride {
            if let cachedPresetTheme, cachedPresetTheme.preset == presetOverride {
                return cachedPresetTheme.theme
            }
            let resolved = MarkdownSyntaxTheme.preset(presetOverride)
            cachedPresetTheme = CachedPresetSyntaxTheme(preset: presetOverride, theme: resolved)
            return resolved
        }
        guard let document else {
            return .builtIn(fallback)
        }
        // Increase Contrast is read when AppKit resolves the dynamic color, not on this
        // path. Keying the cache on it would hop to the main thread for every highlight.
        if let cachedCustomTheme,
           cachedCustomTheme.document == document,
           cachedCustomTheme.fallback == fallback
        {
            return cachedCustomTheme.theme
        }
        let resolved = MarkdownSyntaxTheme.resolving(document, builtIn: fallback)
        cachedCustomTheme = CachedCustomSyntaxTheme(
            document: document,
            fallback: fallback,
            theme: resolved
        )
        return resolved
    }
}

private struct CachedCustomSyntaxTheme {
    var document: CustomThemeDocument
    var fallback: MarkdownEditorTheme
    var theme: MarkdownSyntaxTheme
}

private struct CachedPresetSyntaxTheme {
    var preset: MarkdownEditorStylePreset
    var theme: MarkdownSyntaxTheme
}

/// Parser-backed source styling for Markdown and MDX source mode.
///
/// This remains a facade: callers depend on String + FileKind -> AttributedString.
/// Tree-sitter parsing lives in SyntaxKit. Theme, font, and fold attributes stay here.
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

    public init(
        theme: MarkdownSyntaxTheme = .standard,
        baseFont: NSFont = MarkdownSyntaxHighlighter.defaultFont
    ) {
        self.theme = theme
        self.baseFont = baseFont
    }

    public func highlight(_ text: String, fileKind: FileKind) -> AttributedString {
        attributedText(
            text,
            tokens: (try? MarkdownSyntaxParser().tokens(in: text, fileKind: fileKind)) ?? []
        )
    }

    func highlight(
        _ text: String,
        fileKind: FileKind,
        visibleRange: NSRange,
        developmentPresentation: MarkdownEditorDevelopmentPresentation = .source,
        selection: NSRange? = nil
    ) -> MarkdownHighlightResult {
        highlight(
            text,
            fileKind: fileKind,
            visibleRange: visibleRange,
            parser: try? MarkdownSyntaxParser(),
            developmentPresentation: developmentPresentation,
            selection: selection
        )
    }

    func highlight(
        _ text: String,
        fileKind: FileKind,
        visibleRange: NSRange,
        parser: MarkdownSyntaxParser?,
        developmentPresentation: MarkdownEditorDevelopmentPresentation = .source,
        selection: NSRange? = nil
    ) -> MarkdownHighlightResult {
        guard let parser else {
            let range = MarkdownSyntaxParser.visibleHighlightRange(in: text, requestedRange: visibleRange)
            return MarkdownHighlightResult(
                range: range,
                text: attributedText(text.fragment(in: range) ?? "", tokens: [])
            )
        }

        let foldEnabled = developmentPresentation.enablesInlineFoldReveal
        let visiblePlan = foldEnabled ? parser.visibleTokensAndFoldPlan(
            in: text,
            fileKind: fileKind,
            visibleRange: visibleRange,
            selection: selection ?? NSRange(location: 0, length: 0),
            linkFoldingEnabled: developmentPresentation.enablesLinkFolding
        ) : nil

        let range = visiblePlan?.visibleRange
            ?? MarkdownSyntaxParser.visibleHighlightRange(in: text, requestedRange: visibleRange)
        let fragment = text.fragment(in: range) ?? ""
        let absoluteTokens = visiblePlan?.tokens
            ?? parser.tokens(in: text, fileKind: fileKind, expandedVisibleRange: range)
        let tokens = absoluteTokens
            .compactMap { token -> MarkdownSyntaxToken? in
                guard NSIntersectionRange(token.range, range).length > 0 else {
                    return nil
                }
                return MarkdownSyntaxToken(
                    kind: token.kind,
                    range: NSRange(
                        location: token.range.location - range.location,
                        length: token.range.length
                    )
                )
            }

        let foldPlan = visiblePlan?.foldPlan
        let attributed = mutableAttributedText(fragment, tokens: tokens)
        if let foldPlan {
            WYSIWYGInlineFoldPresentation(theme: theme, baseFont: baseFont).apply(
                plan: foldPlan,
                visibleRange: range,
                to: attributed
            )
        }

        return MarkdownHighlightResult(
            range: range,
            text: AttributedString(attributed),
            foldPlan: foldPlan
        )
    }
}

private extension MarkdownSyntaxHighlighter {
    func attributedText(_ text: String, tokens: [MarkdownSyntaxToken]) -> AttributedString {
        AttributedString(mutableAttributedText(text, tokens: tokens))
    }

    func mutableAttributedText(_ text: String, tokens: [MarkdownSyntaxToken]) -> NSMutableAttributedString {
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: baseFont,
                .foregroundColor: theme.textColor,
            ]
        )

        for token in tokens {
            apply(token, to: attributed)
        }

        return attributed
    }
}

private extension MarkdownSyntaxHighlighter {
    func apply(_ token: MarkdownSyntaxToken, to attributed: NSMutableAttributedString) {
        guard NSMaxRange(token.range) <= attributed.length else {
            return
        }

        if applyBlockToken(token, to: attributed) {
            return
        }

        if applyInlineToken(token, to: attributed) {
            return
        }

        if applyTSXToken(token, to: attributed) {
            return
        }

        applyMDXToken(token, to: attributed)
    }

    func applyBlockToken(_ token: MarkdownSyntaxToken, to attributed: NSMutableAttributedString) -> Bool {
        if applyMetadataToken(token, to: attributed) {
            return true
        }

        if applyHeadingToken(token, to: attributed) {
            return true
        }

        if applyCodeBlockToken(token, to: attributed) {
            return true
        }

        if token.kind == .listMarker || token.kind == .quoteMarker {
            attributed.addAttributes(
                [
                    .foregroundColor: theme.listMarkerColor,
                    .font: boldFont(baseFont),
                ],
                range: token.range
            )
            return true
        }

        if applyTableToken(token, to: attributed) {
            return true
        }

        return false
    }

    func applyTableToken(_ token: MarkdownSyntaxToken, to attributed: NSMutableAttributedString) -> Bool {
        switch token.kind {
        case .tableHeader:
            attributed.addAttribute(.font, value: boldFont(baseFont), range: token.range)
            return true

        case .tableDelimiter, .tablePipe:
            attributed.addAttribute(.foregroundColor, value: theme.mutedColor, range: token.range)
            return true

        default:
            return false
        }
    }

    func applyMetadataToken(_ token: MarkdownSyntaxToken, to attributed: NSMutableAttributedString) -> Bool {
        switch token.kind {
        case .frontmatter:
            attributed.addAttributes(
                [
                    .foregroundColor: theme.frontmatterColor,
                    .backgroundColor: theme.frontmatterBackgroundColor,
                    .font: baseFont,
                ],
                range: token.range
            )
            return true

        case .frontmatterKey:
            attributed.addAttributes(
                [
                    .foregroundColor: theme.frontmatterColor,
                    .font: boldFont(baseFont),
                ],
                range: token.range
            )
            return true

        default:
            return false
        }
    }

    func applyHeadingToken(_ token: MarkdownSyntaxToken, to attributed: NSMutableAttributedString) -> Bool {
        switch token.kind {
        case .headingMarker:
            attributed.addAttributes(
                [
                    .foregroundColor: theme.mutedColor,
                    .font: boldFont(baseFont),
                ],
                range: token.range
            )
            return true

        case let .headingText(level):
            let size = baseFont.pointSize + CGFloat(7 - min(max(level, 1), 6))
            attributed.addAttributes(
                [
                    .font: boldFont(baseFont, size: size),
                    .foregroundColor: theme.headingColor,
                ],
                range: token.range
            )
            return true

        default:
            return false
        }
    }

    func applyCodeBlockToken(_ token: MarkdownSyntaxToken, to attributed: NSMutableAttributedString) -> Bool {
        switch token.kind {
        case .codeBlock:
            attributed.addAttributes(
                [
                    .font: baseFont,
                    .foregroundColor: theme.codeColor,
                    .backgroundColor: theme.codeBackgroundColor,
                ],
                range: token.range
            )
            return true

        case .codeFenceMarker:
            attributed.addAttributes(
                [
                    .foregroundColor: theme.mutedColor,
                    .font: baseFont,
                ],
                range: token.range
            )
            return true

        case .codeFenceInfo:
            attributed.addAttributes(
                [
                    .foregroundColor: theme.codeColor,
                    .font: boldFont(baseFont),
                ],
                range: token.range
            )
            return true

        default:
            return false
        }
    }

    func applyInlineToken(_ token: MarkdownSyntaxToken, to attributed: NSMutableAttributedString) -> Bool {
        switch token.kind {
        case .inlineCode:
            attributed.addAttributes(
                [
                    .font: baseFont,
                    .foregroundColor: theme.codeColor,
                    .backgroundColor: theme.codeBackgroundColor,
                ],
                range: token.range
            )
            return true

        case .strong:
            attributed.addAttribute(
                .font,
                value: boldFont(font(at: token.range.location, in: attributed)),
                range: token.range
            )
            return true

        case .emphasis:
            attributed.addAttribute(
                .font,
                value: italicFont(font(at: token.range.location, in: attributed)),
                range: token.range
            )
            return true

        case .linkText:
            attributed.addAttributes(
                [
                    .foregroundColor: theme.linkColor,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                ],
                range: token.range
            )
            return true

        case .linkDestination:
            attributed.addAttribute(.foregroundColor, value: theme.mutedColor, range: token.range)
            return true

        default:
            return false
        }
    }

    func applyMDXToken(_ token: MarkdownSyntaxToken, to attributed: NSMutableAttributedString) {
        switch token.kind {
        case .mdxSource:
            attributed.addAttributes(
                [
                    .font: baseFont,
                    .foregroundColor: theme.codeColor,
                    .backgroundColor: theme.codeBackgroundColor,
                ],
                range: token.range
            )
        default:
            return
        }
    }

    func applyTSXToken(_ token: MarkdownSyntaxToken, to attributed: NSMutableAttributedString) -> Bool {
        switch token.kind {
        case .tsxKeyword:
            attributed.addAttributes(
                [
                    .font: boldFont(baseFont),
                    .foregroundColor: theme.tsxKeywordColor,
                ],
                range: token.range
            )
            return true

        case .tsxString:
            attributed.addAttribute(.foregroundColor, value: theme.tsxStringColor, range: token.range)
            return true

        case .tsxTag:
            attributed.addAttributes(
                [
                    .font: boldFont(baseFont),
                    .foregroundColor: theme.tsxTagColor,
                ],
                range: token.range
            )
            return true

        case .tsxAttribute:
            attributed.addAttribute(.foregroundColor, value: theme.tsxAttributeColor, range: token.range)
            return true

        case .tsxPunctuation:
            attributed.addAttribute(.foregroundColor, value: theme.tsxPunctuationColor, range: token.range)
            return true

        default:
            return false
        }
    }
}

private extension String {
    func fragment(in range: NSRange) -> String? {
        guard let stringRange = Range(range, in: self) else {
            return nil
        }
        return String(self[stringRange])
    }
}
