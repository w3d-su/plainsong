import AppKit

public extension MarkdownSyntaxTheme {
    /// ASCII Glass: phosphor-terminal colors over a transparent editor background, so the
    /// App's animated frosted-glass backdrop shows through (agent.md §11). Light and dark
    /// are separate fixed palettes resolved from the appearance, like the imported themes.
    ///
    /// While Increase Contrast is on, every slot resolves to the `standard` color —
    /// including the opaque standard text background — as imported themes do.
    static var asciiGlass: MarkdownSyntaxTheme {
        ASCIIGlassSlots.shared
    }
}

/// Builds the palette once. `MarkdownSyntaxHighlighter` resolves the built-in theme on
/// every highlight pass off the main actor, and one dynamic `NSColor` registration per
/// slot per pass would leak named colors: AppKit keeps the first provider registered for
/// a name, so the later objects would be dead weight. `NSColor` is immutable once created
/// and the palette never changes, so sharing it across threads is safe.
enum ASCIIGlassSlots {
    nonisolated(unsafe) static let shared = make()

    private static func make() -> MarkdownSyntaxTheme {
        let standard = MarkdownSyntaxTheme.standard
        return MarkdownSyntaxTheme(
            textColor: slot("text", light: 0x142B23, dark: 0xE2F4EA, standard: standard.textColor),
            mutedColor: slot("muted", light: 0x4E6A61, dark: 0x8FAEA2, standard: standard.mutedColor),
            headingColor: slot("heading", light: 0x007259, dark: 0x6FF3BC, standard: standard.headingColor),
            linkColor: slot("link", light: 0x0A6CAE, dark: 0x74D9FF, standard: standard.linkColor),
            codeColor: slot("code", light: 0x964E0A, dark: 0xFFC57A, standard: standard.codeColor),
            codeBackgroundColor: slot(
                "codeBackground",
                light: 0x14352B, lightAlpha: 0.07,
                dark: 0x9FFFD9, darkAlpha: 0.07,
                standard: standard.codeBackgroundColor
            ),
            frontmatterColor: slot("frontmatter", light: 0x5F33C4, dark: 0xCDABFF, standard: standard.frontmatterColor),
            frontmatterBackgroundColor: slot(
                "frontmatterBackground",
                light: 0x5F33C4, lightAlpha: 0.07,
                dark: 0xCDABFF, darkAlpha: 0.08,
                standard: standard.frontmatterBackgroundColor
            ),
            listMarkerColor: slot("listMarker", light: 0xB2107E, dark: 0xFF8FCE, standard: standard.listMarkerColor),
            tsxKeywordColor: slot("tsxKeyword", light: 0xB2107E, dark: 0xFF8FCE, standard: standard.tsxKeywordColor),
            tsxStringColor: slot("tsxString", light: 0x1C7A38, dark: 0x9FF2B2, standard: standard.tsxStringColor),
            tsxTagColor: slot("tsxTag", light: 0x0A6CAE, dark: 0x74D9FF, standard: standard.tsxTagColor),
            tsxAttributeColor: slot("tsxAttribute", light: 0x5F33C4, dark: 0xCDABFF, standard: standard.tsxAttributeColor),
            tsxPunctuationColor: slot(
                "tsxPunctuation", light: 0x4E6A61, dark: 0x8FAEA2, standard: standard.tsxPunctuationColor
            ),
            backgroundColor: slot(
                "background",
                light: 0xFFFFFF, lightAlpha: 0,
                dark: 0x000000, darkAlpha: 0,
                standard: standard.backgroundColor
            ),
            selectionColor: slot(
                "selection",
                light: 0x00856A, lightAlpha: 0.24,
                dark: 0x6FF3BC, darkAlpha: 0.28,
                standard: standard.selectionColor
            ),
            caretColor: slot("caret", light: 0x007259, dark: 0x6FF3BC, standard: standard.caretColor)
        )
    }

    /// One dynamic slot. The name is constant per slot because AppKit keeps the first
    /// provider registered for a name and these values never change.
    static func slot(
        _ key: String,
        light: UInt32,
        lightAlpha: CGFloat = 1,
        dark: UInt32,
        darkAlpha: CGFloat = 1,
        standard: NSColor
    ) -> NSColor {
        let lightColor = color(light, alpha: lightAlpha)
        let darkColor = color(dark, alpha: darkAlpha)
        return NSColor(name: NSColor.Name("plainsong.ascii-glass.\(key)")) { appearance in
            if EditorThemeDynamicColor.increaseContrast.withLock({ $0 }) {
                return standard
            }
            return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? darkColor : lightColor
        }
    }

    static func color(_ rgb: UInt32, alpha: CGFloat) -> NSColor {
        NSColor(
            srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: alpha
        )
    }
}
