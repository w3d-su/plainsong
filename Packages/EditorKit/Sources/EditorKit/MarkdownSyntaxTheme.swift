import AppKit

public enum MarkdownEditorTheme: String, CaseIterable, Codable, Identifiable, Sendable {
    case standard
    case graphite
    case frostGlass = "frost-glass"

    public var id: String {
        rawValue
    }

    public var displayName: String {
        switch self {
        case .standard:
            "Plainsong"
        case .graphite:
            "Graphite"
        case .frostGlass:
            "Frost Glass"
        }
    }

    /// Themes that paint their own animated backdrop behind the text. The editor background
    /// becomes clear so the backdrop shows through.
    public var usesAnimatedBackdrop: Bool {
        switch self {
        case .frostGlass:
            true
        case .standard, .graphite:
            false
        }
    }
}

/// Source editor colors used by the pragmatic M1 highlighter.
public struct MarkdownSyntaxTheme {
    public var textColor: NSColor
    public var mutedColor: NSColor
    public var headingColor: NSColor
    public var linkColor: NSColor
    public var codeColor: NSColor
    public var codeBackgroundColor: NSColor
    public var frontmatterColor: NSColor
    public var frontmatterBackgroundColor: NSColor
    public var listMarkerColor: NSColor
    public var tsxKeywordColor: NSColor
    public var tsxStringColor: NSColor
    public var tsxTagColor: NSColor
    public var tsxAttributeColor: NSColor
    public var tsxPunctuationColor: NSColor
    public var backgroundColor: NSColor
    public var selectionColor: NSColor
    public var caretColor: NSColor
    /// Nil means the gutter track follows the editor background, which is the built-in behavior.
    public var gutterBackgroundColor: NSColor?

    public init(
        textColor: NSColor,
        mutedColor: NSColor,
        headingColor: NSColor,
        linkColor: NSColor,
        codeColor: NSColor,
        codeBackgroundColor: NSColor,
        frontmatterColor: NSColor,
        frontmatterBackgroundColor: NSColor,
        listMarkerColor: NSColor,
        tsxKeywordColor: NSColor,
        tsxStringColor: NSColor,
        tsxTagColor: NSColor,
        tsxAttributeColor: NSColor,
        tsxPunctuationColor: NSColor,
        backgroundColor: NSColor = .textBackgroundColor,
        selectionColor: NSColor = .selectedTextBackgroundColor,
        caretColor: NSColor = .textInsertionPointColor,
        gutterBackgroundColor: NSColor? = nil
    ) {
        self.textColor = textColor
        self.mutedColor = mutedColor
        self.headingColor = headingColor
        self.linkColor = linkColor
        self.codeColor = codeColor
        self.codeBackgroundColor = codeBackgroundColor
        self.frontmatterColor = frontmatterColor
        self.frontmatterBackgroundColor = frontmatterBackgroundColor
        self.listMarkerColor = listMarkerColor
        self.tsxKeywordColor = tsxKeywordColor
        self.tsxStringColor = tsxStringColor
        self.tsxTagColor = tsxTagColor
        self.tsxAttributeColor = tsxAttributeColor
        self.tsxPunctuationColor = tsxPunctuationColor
        self.backgroundColor = backgroundColor
        self.selectionColor = selectionColor
        self.caretColor = caretColor
        self.gutterBackgroundColor = gutterBackgroundColor
    }

    public static var standard: MarkdownSyntaxTheme {
        MarkdownSyntaxTheme(
            textColor: .labelColor,
            mutedColor: .secondaryLabelColor,
            headingColor: .labelColor,
            linkColor: .linkColor,
            codeColor: .systemPurple,
            codeBackgroundColor: .controlBackgroundColor.withAlphaComponent(0.8),
            frontmatterColor: .systemTeal,
            frontmatterBackgroundColor: .controlBackgroundColor.withAlphaComponent(0.6),
            listMarkerColor: .systemOrange,
            tsxKeywordColor: .systemPink,
            tsxStringColor: .systemGreen,
            tsxTagColor: .systemBlue,
            tsxAttributeColor: .systemTeal,
            tsxPunctuationColor: .secondaryLabelColor
        )
    }

    public static func builtIn(_ theme: MarkdownEditorTheme) -> MarkdownSyntaxTheme {
        switch theme {
        case .standard:
            standard
        case .graphite:
            graphite
        case .frostGlass:
            frostGlass
        }
    }

    public static var graphite: MarkdownSyntaxTheme {
        MarkdownSyntaxTheme(
            textColor: .labelColor,
            mutedColor: .tertiaryLabelColor,
            headingColor: .controlAccentColor,
            linkColor: .linkColor,
            codeColor: .systemIndigo,
            codeBackgroundColor: .controlBackgroundColor.withAlphaComponent(0.7),
            frontmatterColor: .systemBrown,
            frontmatterBackgroundColor: .controlBackgroundColor.withAlphaComponent(0.55),
            listMarkerColor: .systemGray,
            tsxKeywordColor: .systemPurple,
            tsxStringColor: .systemGreen,
            tsxTagColor: .systemBlue,
            tsxAttributeColor: .systemTeal,
            tsxPunctuationColor: .secondaryLabelColor
        )
    }

    /// Frost Glass: an icy palette over a clear editor background. The App layer paints the
    /// animated ASCII backdrop behind the document; Increase Contrast keeps the built-in
    /// colors and an opaque background.
    public static var frostGlass: MarkdownSyntaxTheme {
        MarkdownSyntaxTheme(
            textColor: frostColor(light: "#1D2B3A", dark: "#D7E9FF", slot: "text", builtIn: .labelColor),
            mutedColor: frostColor(light: "#5E7A96", dark: "#8FA9C4", slot: "muted", builtIn: .secondaryLabelColor),
            headingColor: frostColor(
                light: "#0B6BCB",
                dark: "#7CC4FF",
                slot: "heading",
                builtIn: .controlAccentColor
            ),
            linkColor: frostColor(light: "#0A84FF", dark: "#64B5FF", slot: "link", builtIn: .linkColor),
            codeColor: frostColor(light: "#7D3CFF", dark: "#B79CFF", slot: "code", builtIn: .systemIndigo),
            codeBackgroundColor: frostColor(
                light: "#0B6BCB",
                dark: "#7CC4FF",
                slot: "codeBackground",
                builtIn: .controlBackgroundColor.withAlphaComponent(0.7),
                alpha: 0.10
            ),
            frontmatterColor: frostColor(
                light: "#0E9594",
                dark: "#5AC8C8",
                slot: "frontmatter",
                builtIn: .systemBrown
            ),
            frontmatterBackgroundColor: frostColor(
                light: "#0E9594",
                dark: "#5AC8C8",
                slot: "frontmatterBackground",
                builtIn: .controlBackgroundColor.withAlphaComponent(0.55),
                alpha: 0.10
            ),
            listMarkerColor: frostColor(
                light: "#E8890C",
                dark: "#FFB86B",
                slot: "listMarker",
                builtIn: .systemGray
            ),
            tsxKeywordColor: frostColor(
                light: "#D12F8B",
                dark: "#FF7AB8",
                slot: "tsxKeyword",
                builtIn: .systemPurple
            ),
            tsxStringColor: frostColor(
                light: "#1E7E34",
                dark: "#6FDD8B",
                slot: "tsxString",
                builtIn: .systemGreen
            ),
            tsxTagColor: frostColor(light: "#0A84FF", dark: "#64B5FF", slot: "tsxTag", builtIn: .systemBlue),
            tsxAttributeColor: frostColor(
                light: "#0E9594",
                dark: "#5AC8C8",
                slot: "tsxAttribute",
                builtIn: .systemTeal
            ),
            tsxPunctuationColor: frostColor(
                light: "#5E7A96",
                dark: "#8FA9C4",
                slot: "tsxPunctuation",
                builtIn: .secondaryLabelColor
            ),
            backgroundColor: frostBackgroundColor,
            selectionColor: frostColor(
                light: "#0A84FF",
                dark: "#64B5FF",
                slot: "selection",
                builtIn: .selectedTextBackgroundColor,
                alpha: 0.28
            ),
            caretColor: frostColor(
                light: "#0A84FF",
                dark: "#9CD1FF",
                slot: "caret",
                builtIn: .textInsertionPointColor
            )
        )
    }

    /// Clear so the animated backdrop shows through; opaque under Increase Contrast, where
    /// the editor falls back to the built-in chrome.
    private static var frostBackgroundColor: NSColor {
        NSColor(name: NSColor.Name("plainsong.frost.background.clear")) { _ in
            if EditorThemeDynamicColor.increaseContrast.withLock({ $0 }) {
                return .textBackgroundColor
            }
            return .clear
        }
    }

    /// A fixed light/dark pair as a dynamic color, so one theme follows the appearance.
    /// Under Increase Contrast the built-in color is used instead, matching custom themes.
    private static func frostColor(
        light lightHex: String,
        dark darkHex: String,
        slot: String,
        builtIn builtInColor: NSColor,
        alpha: CGFloat = 1
    ) -> NSColor {
        let light = NSColor(srgbHex: lightHex) ?? .labelColor
        let dark = NSColor(srgbHex: darkHex) ?? .labelColor
        let name = NSColor.Name("plainsong.frost.\(slot).\(lightHex).\(darkHex).\(alpha)")
        return NSColor(name: name) { appearance in
            if EditorThemeDynamicColor.increaseContrast.withLock({ $0 }) {
                return builtInColor
            }
            let baseColor = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return alpha == 1 ? baseColor : baseColor.withAlphaComponent(alpha)
        }
    }
}

private extension NSColor {
    convenience init?(srgbHex hex: String) {
        let digits = hex.dropFirst()
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        self.init(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }
}
