import AppKit

public extension MarkdownSyntaxTheme {
    /// Prism Glass: text colors for frosted glass over prismatic light (`PrismGlassPalette`).
    ///
    /// The background is clear, so the `PrismGlassBackdropView` the App places behind the
    /// editor shows through it and through the gutter. Under Increase Contrast every slot,
    /// the background included, is the standard theme's color, as for imported themes
    /// (14e1b24a:agent.md §11); the App then shows no backdrop.
    ///
    /// The colors are made once: equal attributes must stay identical objects so applying a
    /// highlight skips unchanged runs (14e1b24a:agent.md §6.2).
    static var prismGlass: MarkdownSyntaxTheme {
        PrismGlassSyntaxColors.theme
    }
}

public extension PrismGlassPalette.Variant {
    /// Dark for every dark appearance, including the high-contrast one; light otherwise.
    init(appearance: NSAppearance) {
        self = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }
}

enum PrismGlassSyntaxColors {
    /// Immutable after creation; `NSColor` is safe to read from any thread.
    nonisolated(unsafe) static let theme = make()

    /// Increase Contrast, from the flag preferences keep, as for imported themes. The
    /// provider never calls `NSWorkspace`, since AppKit may resolve a color on any thread.
    static var usesBuiltInColors: Bool {
        EditorThemeDynamicColor.increaseContrast.withLock { $0 }
    }

    private static func make() -> MarkdownSyntaxTheme {
        let standard = MarkdownSyntaxTheme.standard
        return MarkdownSyntaxTheme(
            textColor: color("text", \.text, builtIn: standard.textColor),
            mutedColor: color("muted", \.muted, builtIn: standard.mutedColor),
            headingColor: color("heading", \.heading, builtIn: standard.headingColor),
            linkColor: color("link", \.link, builtIn: standard.linkColor),
            codeColor: color("code", \.code, builtIn: standard.codeColor),
            codeBackgroundColor: color("codeBackground", \.codeBackground, builtIn: standard.codeBackgroundColor),
            frontmatterColor: color("frontmatter", \.frontmatter, builtIn: standard.frontmatterColor),
            frontmatterBackgroundColor: color(
                "frontmatterBackground",
                \.frontmatterBackground,
                builtIn: standard.frontmatterBackgroundColor
            ),
            listMarkerColor: color("listMarker", \.listMarker, builtIn: standard.listMarkerColor),
            tsxKeywordColor: color("tsxKeyword", \.tsxKeyword, builtIn: standard.tsxKeywordColor),
            tsxStringColor: color("tsxString", \.tsxString, builtIn: standard.tsxStringColor),
            tsxTagColor: color("tsxTag", \.tsxTag, builtIn: standard.tsxTagColor),
            tsxAttributeColor: color("tsxAttribute", \.tsxAttribute, builtIn: standard.tsxAttributeColor),
            tsxPunctuationColor: color("tsxPunctuation", \.tsxPunctuation, builtIn: standard.tsxPunctuationColor),
            backgroundColor: NSColor(name: NSColor.Name("plainsong.prismGlass.background")) { _ in
                usesBuiltInColors ? standard.backgroundColor : .clear
            },
            selectionColor: color("selection", \.selection, builtIn: standard.selectionColor),
            caretColor: color("caret", \.caret, builtIn: standard.caretColor),
            gutterBackgroundColor: nil
        )
    }

    /// Both variants are made here, once: AppKit resolves the color on every draw.
    private static func color(
        _ name: String,
        _ slot: KeyPath<PrismGlassPalette.Text, PrismGlassRGBA>,
        builtIn: NSColor
    ) -> NSColor {
        let light = nsColor(PrismGlassPalette.light.text[keyPath: slot])
        let dark = nsColor(PrismGlassPalette.dark.text[keyPath: slot])
        return NSColor(name: NSColor.Name("plainsong.prismGlass.\(name)")) { appearance in
            if usesBuiltInColors {
                return builtIn
            }
            return PrismGlassPalette.Variant(appearance: appearance) == .dark ? dark : light
        }
    }

    private static func nsColor(_ rgba: PrismGlassRGBA) -> NSColor {
        NSColor(srgbRed: rgba.red, green: rgba.green, blue: rgba.blue, alpha: rgba.alpha)
    }
}
