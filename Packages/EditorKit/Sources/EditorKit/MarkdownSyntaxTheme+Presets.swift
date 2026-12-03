import AppKit

public extension MarkdownSyntaxTheme {
    /// Resolves a built-in app-theme editor preset into dynamic light/dark colors that honor
    /// both Increase Contrast and Reduce Transparency without reloading the document.
    static func preset(_ preset: MarkdownEditorStylePreset) -> MarkdownSyntaxTheme {
        #if DEBUG
            EditorThemeResolutionProbe.recordResolve()
        #endif
        switch preset {
        case .asciiFrost:
            return asciiFrostPreset
        }
    }

    private static var asciiFrostPreset: MarkdownSyntaxTheme {
        let base = MarkdownSyntaxTheme.standard

        return MarkdownSyntaxTheme(
            textColor: dynamicPresetColor(
                slot: "text",
                light: srgb(0x0F172A),
                dark: srgb(0xE6F1F5),
                highContrast: base.textColor
            ),
            mutedColor: dynamicPresetColor(
                slot: "muted",
                light: srgb(0x4B6275),
                dark: srgb(0x7E97AA),
                highContrast: base.mutedColor
            ),
            headingColor: dynamicPresetColor(
                slot: "heading",
                light: srgb(0x0F766E),
                dark: srgb(0x67E8F9),
                highContrast: base.headingColor
            ),
            linkColor: dynamicPresetColor(
                slot: "link",
                light: srgb(0x0369A1),
                dark: srgb(0x7DD3FC),
                highContrast: base.linkColor
            ),
            codeColor: dynamicPresetColor(
                slot: "code",
                light: srgb(0x6D28D9),
                dark: srgb(0xA7F3D0),
                highContrast: base.codeColor
            ),
            codeBackgroundColor: dynamicPresetColor(
                slot: "codeBackground",
                light: srgb(0xDCECF4, alpha: 0.76),
                dark: srgb(0x122330, alpha: 0.78),
                lightOpaque: srgb(0xDCECF4, alpha: 0.96),
                darkOpaque: srgb(0x122330, alpha: 0.96),
                highContrast: base.codeBackgroundColor
            ),
            frontmatterColor: dynamicPresetColor(
                slot: "frontmatter",
                light: srgb(0x0E7490),
                dark: srgb(0xFCD34D),
                highContrast: base.frontmatterColor
            ),
            frontmatterBackgroundColor: dynamicPresetColor(
                slot: "frontmatterBackground",
                light: srgb(0xDCF1F0, alpha: 0.65),
                dark: srgb(0x16222D, alpha: 0.70),
                lightOpaque: srgb(0xDCF1F0, alpha: 0.96),
                darkOpaque: srgb(0x16222D, alpha: 0.96),
                highContrast: base.frontmatterBackgroundColor
            ),
            listMarkerColor: dynamicPresetColor(
                slot: "listMarker",
                light: srgb(0xB45309),
                dark: srgb(0x38BDF8),
                highContrast: base.listMarkerColor
            ),
            tsxKeywordColor: dynamicPresetColor(
                slot: "tsxKeyword",
                light: srgb(0xBE185D),
                dark: srgb(0xF472B6),
                highContrast: base.tsxKeywordColor
            ),
            tsxStringColor: dynamicPresetColor(
                slot: "tsxString",
                light: srgb(0x15803D),
                dark: srgb(0x86EFAC),
                highContrast: base.tsxStringColor
            ),
            tsxTagColor: dynamicPresetColor(
                slot: "tsxTag",
                light: srgb(0x0369A1),
                dark: srgb(0x67E8F9),
                highContrast: base.tsxTagColor
            ),
            tsxAttributeColor: dynamicPresetColor(
                slot: "tsxAttribute",
                light: srgb(0x0F766E),
                dark: srgb(0xFCD34D),
                highContrast: base.tsxAttributeColor
            ),
            tsxPunctuationColor: dynamicPresetColor(
                slot: "tsxPunctuation",
                light: srgb(0x475569),
                dark: srgb(0x94A3B8),
                highContrast: base.tsxPunctuationColor
            ),
            backgroundColor: dynamicPresetColor(
                slot: "background",
                light: srgb(0xF5FAFC, alpha: 0.86),
                dark: srgb(0x0B1118, alpha: 0.82),
                lightOpaque: srgb(0xF5FAFC, alpha: 1.0),
                darkOpaque: srgb(0x0B1118, alpha: 1.0),
                highContrast: base.backgroundColor
            ),
            selectionColor: dynamicPresetColor(
                slot: "selection",
                light: srgb(0x0F766E, alpha: 0.20),
                dark: srgb(0x2DD4BF, alpha: 0.28),
                highContrast: base.selectionColor
            ),
            caretColor: dynamicPresetColor(
                slot: "caret",
                light: srgb(0x0F766E),
                dark: srgb(0x5EEAD4),
                highContrast: base.caretColor
            ),
            gutterBackgroundColor: dynamicPresetColor(
                slot: "gutter",
                light: srgb(0xECF4F8, alpha: 0.78),
                dark: srgb(0x090F16, alpha: 0.74),
                lightOpaque: srgb(0xECF4F8, alpha: 1.0),
                darkOpaque: srgb(0x090F16, alpha: 1.0),
                highContrast: base.backgroundColor
            ),
            selectedLineHighlightColor: dynamicPresetColor(
                slot: "selectedLineHighlight",
                light: srgb(0x0F766E, alpha: 0.06),
                dark: srgb(0x5EEAD4, alpha: 0.08),
                highContrast: EditorSyntaxThemeChrome.defaultSelectedLineHighlightColor
            ),
            gutterSeparatorColor: dynamicPresetColor(
                slot: "gutterSeparator",
                light: srgb(0x0F766E, alpha: 0.18),
                dark: srgb(0x5EEAD4, alpha: 0.22),
                highContrastLight: srgb(0x0F766E, alpha: 0.42),
                highContrastDark: srgb(0x5EEAD4, alpha: 0.46)
            )
        )
    }

    private static func dynamicPresetColor(
        slot: String,
        light: NSColor,
        dark: NSColor,
        lightOpaque: NSColor? = nil,
        darkOpaque: NSColor? = nil,
        highContrast: NSColor? = nil,
        highContrastLight: NSColor? = nil,
        highContrastDark: NSColor? = nil
    ) -> NSColor {
        let name = NSColor.Name("plainsong.preset.ascii-frost.\(slot)")
        return NSColor(name: name) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            if EditorThemeDynamicColor.increaseContrast.withLock({ $0 }) {
                if isDark, let highContrastDark {
                    return highContrastDark
                }
                if !isDark, let highContrastLight {
                    return highContrastLight
                }
                if let highContrast {
                    return highContrast
                }
            }
            if EditorThemeDynamicColor.reduceTransparency.withLock({ $0 }) {
                if isDark, let darkOpaque {
                    return darkOpaque
                }
                if !isDark, let lightOpaque {
                    return lightOpaque
                }
            }
            return isDark ? dark : light
        }
    }

    private static func srgb(_ hex: UInt32, alpha: CGFloat = 1.0) -> NSColor {
        let red = CGFloat((hex >> 16) & 0xFF) / 255
        let green = CGFloat((hex >> 8) & 0xFF) / 255
        let blue = CGFloat(hex & 0xFF) / 255
        return NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }
}
