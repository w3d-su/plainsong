import AppKit

public extension MarkdownSyntaxTheme {
    /// ASCII Glass: phosphor greens, cyan and amber over a clear editor background, so the
    /// App's frosted backdrop shows through. Light and dark each have their own palette.
    ///
    /// While Increase Contrast is on this is the `standard` theme, opaque background included
    /// (agent.md §11). Returning other color objects matters: the editor chrome reassigns a
    /// color only when the object changes, and STTextView turns its background into a fixed
    /// `CGColor` when it is assigned, so the same dynamic color would stay clear. Each slot
    /// still falls back to `standard` on its own, for runs colored just before the switch.
    static var asciiGlass: MarkdownSyntaxTheme {
        EditorThemeDynamicColor.increaseContrast.withLock { $0 } ? .standard : ASCIIGlassColor.palette
    }
}

enum ASCIIGlassColor {
    /// Built once: highlighting asks for the built-in palette off the main actor on every
    /// pass, and each slot is a named dynamic color. `NSColor` is immutable and safe to read
    /// from any thread once made.
    nonisolated(unsafe) static let palette = makePalette()

    private static func makePalette() -> MarkdownSyntaxTheme {
        let standard = MarkdownSyntaxTheme.standard
        // Each slot: key, light sRGB, dark sRGB, then the standard color Increase Contrast uses.
        func opaque(_ key: String, _ light: UInt32, _ dark: UInt32, _ fallback: NSColor) -> NSColor {
            slot(key, light: light, dark: dark, standard: fallback)
        }
        // Translucent slots also take each appearance's alpha.
        func tinted(
            _ key: String,
            _ light: UInt32,
            _ dark: UInt32,
            alpha: (light: CGFloat, dark: CGFloat),
            _ fallback: NSColor
        ) -> NSColor {
            slot(key, light: light, lightAlpha: alpha.light, dark: dark, darkAlpha: alpha.dark, standard: fallback)
        }
        return MarkdownSyntaxTheme(
            textColor: opaque("text", 0x15231F, 0xE8F3EE, standard.textColor),
            mutedColor: opaque("muted", 0x4F6A62, 0x8FB3A8, standard.mutedColor),
            headingColor: opaque("heading", 0x007A55, 0x7DFFC7, standard.headingColor),
            linkColor: opaque("link", 0x0A6EB4, 0x78D7FF, standard.linkColor),
            codeColor: opaque("code", 0xA8510A, 0xFFC27A, standard.codeColor),
            codeBackgroundColor: tinted(
                "codeBackground",
                0x000000,
                0xFFFFFF,
                alpha: (0.06, 0.07),
                standard.codeBackgroundColor
            ),
            frontmatterColor: opaque("frontmatter", 0x6A3BD0, 0xC9A8FF, standard.frontmatterColor),
            frontmatterBackgroundColor: tinted(
                "frontmatterBackground",
                0x6A3BD0,
                0xC9A8FF,
                alpha: (0.07, 0.08),
                standard.frontmatterBackgroundColor
            ),
            listMarkerColor: opaque("listMarker", 0xC0157A, 0xFF8AD1, standard.listMarkerColor),
            tsxKeywordColor: opaque("tsxKeyword", 0xC0157A, 0xFF8AD1, standard.tsxKeywordColor),
            tsxStringColor: opaque("tsxString", 0x1A7F3C, 0xA6F7B5, standard.tsxStringColor),
            tsxTagColor: opaque("tsxTag", 0x0A6EB4, 0x78D7FF, standard.tsxTagColor),
            tsxAttributeColor: opaque("tsxAttribute", 0x6A3BD0, 0xC9A8FF, standard.tsxAttributeColor),
            tsxPunctuationColor: opaque("tsxPunctuation", 0x4F6A62, 0x8FB3A8, standard.tsxPunctuationColor),
            // Clear in both appearances: the App's frosted backdrop shows through.
            backgroundColor: tinted("background", 0xFFFFFF, 0x000000, alpha: (0, 0), standard.backgroundColor),
            selectionColor: tinted("selection", 0x00A870, 0x7DFFC7, alpha: (0.22, 0.26), standard.selectionColor),
            caretColor: opaque("caret", 0x007A55, 0x7DFFC7, standard.caretColor)
        )
    }

    /// One dynamic slot. The name is constant per slot: AppKit keeps the first provider
    /// registered for a name, and these values never change.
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
