import AppKit

public extension MarkdownSyntaxTheme {
    /// Frosted source chrome for the ASCII Frost app theme. The editor and gutter stay
    /// transparent so the animated window backdrop remains visible. Increase Contrast
    /// restores opaque system surfaces and high-contrast system text.
    static var asciiFrost: MarkdownSyntaxTheme {
        MarkdownSyntaxTheme(
            textColor: frostColor(
                light: 0x163A47,
                dark: 0xE6F7FF,
                highContrast: .labelColor,
                slot: "text"
            ),
            mutedColor: frostColor(
                light: 0x5B7781,
                dark: 0xA8C4CF,
                highContrast: .secondaryLabelColor,
                slot: "muted"
            ),
            headingColor: frostColor(
                light: 0x086B79,
                dark: 0x8CF5FF,
                highContrast: .labelColor,
                slot: "heading"
            ),
            linkColor: frostColor(
                light: 0x0068B8,
                dark: 0x73CBFF,
                highContrast: .linkColor,
                slot: "link"
            ),
            codeColor: frostColor(
                light: 0x6E3EAD,
                dark: 0xD8B9FF,
                highContrast: .systemPurple,
                slot: "code"
            ),
            codeBackgroundColor: frostColor(
                light: 0xDDF4FA,
                dark: 0x203B48,
                alpha: 0.72,
                highContrast: .textBackgroundColor,
                slot: "code-background"
            ),
            frontmatterColor: frostColor(
                light: 0x7A5008,
                dark: 0xFFD79A,
                highContrast: .systemBrown,
                slot: "frontmatter"
            ),
            frontmatterBackgroundColor: frostColor(
                light: 0xE7F6FA,
                dark: 0x1B3540,
                alpha: 0.64,
                highContrast: .textBackgroundColor,
                slot: "frontmatter-background"
            ),
            listMarkerColor: frostColor(
                light: 0x237A8A,
                dark: 0x75DCE8,
                highContrast: .systemTeal,
                slot: "list-marker"
            ),
            tsxKeywordColor: frostColor(
                light: 0xA12D79,
                dark: 0xFF9BD6,
                highContrast: .systemPink,
                slot: "tsx-keyword"
            ),
            tsxStringColor: frostColor(
                light: 0x176C4F,
                dark: 0x8BE9B1,
                highContrast: .systemGreen,
                slot: "tsx-string"
            ),
            tsxTagColor: frostColor(
                light: 0x0B5CA8,
                dark: 0x82C7FF,
                highContrast: .systemBlue,
                slot: "tsx-tag"
            ),
            tsxAttributeColor: frostColor(
                light: 0x086B79,
                dark: 0x8DEFF7,
                highContrast: .systemTeal,
                slot: "tsx-attribute"
            ),
            tsxPunctuationColor: frostColor(
                light: 0x647A83,
                dark: 0xB2CBD5,
                highContrast: .secondaryLabelColor,
                slot: "tsx-punctuation"
            ),
            backgroundColor: frostColor(
                light: 0xFFFFFF,
                dark: 0x000000,
                alpha: 0,
                highContrast: .textBackgroundColor,
                slot: "background"
            ),
            selectionColor: frostColor(
                light: 0x55B8CF,
                dark: 0x5DCAE3,
                alpha: 0.34,
                highContrast: .selectedTextBackgroundColor,
                slot: "selection"
            ),
            caretColor: frostColor(
                light: 0x087A8C,
                dark: 0xA8F5FF,
                highContrast: .textInsertionPointColor,
                slot: "caret"
            )
        )
    }

    private static func frostColor(
        light: UInt32,
        dark: UInt32,
        alpha: CGFloat = 1,
        highContrast: NSColor,
        slot: String
    ) -> NSColor {
        NSColor(name: NSColor.Name("plainsong.theme.ascii-frost.\(slot)")) { appearance in
            if EditorThemeDynamicColor.increaseContrast.withLock({ $0 }) {
                return highContrast
            }
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(
                srgbRed: CGFloat((isDark ? dark : light) >> 16) / 255,
                green: CGFloat(((isDark ? dark : light) >> 8) & 0xFF) / 255,
                blue: CGFloat((isDark ? dark : light) & 0xFF) / 255,
                alpha: alpha
            )
        }
    }
}
