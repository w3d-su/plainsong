import AppKit

public enum MarkdownEditorTheme: String, CaseIterable, Codable, Identifiable, Sendable {
    case standard
    case graphite
    case asciiGlass = "ascii-glass"

    public var id: String {
        rawValue
    }

    public var displayName: String {
        switch self {
        case .standard:
            "Plainsong"
        case .graphite:
            "Graphite"
        case .asciiGlass:
            "ASCII Glass"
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
        case .asciiGlass:
            asciiGlass
        }
    }

    /// Phosphor on a clear field so the window's glass backdrop shows through.
    /// Increase Contrast swaps in an opaque palette; the provider reads the same
    /// flag the custom-theme colors use, and does not call `NSWorkspace`.
    public static var asciiGlass: MarkdownSyntaxTheme {
        if EditorThemeDynamicColor.increaseContrast.withLock({ $0 }) {
            return asciiGlassIncreasedContrast
        }
        return asciiGlassField
    }

    private static var asciiGlassField: MarkdownSyntaxTheme {
        MarkdownSyntaxTheme(
            textColor: phosphor(0.847, 1, 0.910),
            mutedColor: phosphor(0.490, 0.620, 0.549),
            headingColor: phosphor(0.925, 1, 0.953),
            linkColor: phosphor(0.604, 0.843, 1),
            codeColor: phosphor(0.902, 1, 0.541),
            codeBackgroundColor: phosphor(0.031, 0.110, 0.078, 0.45),
            frontmatterColor: phosphor(0.494, 0.878, 1),
            frontmatterBackgroundColor: phosphor(0.031, 0.090, 0.078, 0.40),
            listMarkerColor: phosphor(0.714, 1, 0.478),
            tsxKeywordColor: phosphor(0.490, 1, 0.702),
            tsxStringColor: phosphor(0.906, 1, 0.541),
            tsxTagColor: phosphor(0.776, 0.969, 1),
            tsxAttributeColor: phosphor(0.902, 0.765, 0.416),
            tsxPunctuationColor: phosphor(0.490, 0.620, 0.549),
            backgroundColor: phosphor(0, 0, 0, 0),
            selectionColor: phosphor(0.490, 1, 0.702, 0.28),
            caretColor: phosphor(0.780, 1, 0.886),
            gutterBackgroundColor: phosphor(0, 0, 0, 0)
        )
    }

    private static var asciiGlassIncreasedContrast: MarkdownSyntaxTheme {
        MarkdownSyntaxTheme(
            textColor: phosphor(0.953, 1, 0.969),
            mutedColor: phosphor(0.760, 0.910, 0.820),
            headingColor: phosphor(1, 1, 1),
            linkColor: phosphor(0.720, 0.910, 1),
            codeColor: phosphor(0.950, 1, 0.620),
            codeBackgroundColor: phosphor(0.024, 0.125, 0.086),
            frontmatterColor: phosphor(0.620, 0.930, 1),
            frontmatterBackgroundColor: phosphor(0.020, 0.090, 0.070),
            listMarkerColor: phosphor(0.800, 1, 0.560),
            tsxKeywordColor: phosphor(0.620, 1, 0.780),
            tsxStringColor: phosphor(0.950, 1, 0.620),
            tsxTagColor: phosphor(0.850, 0.980, 1),
            tsxAttributeColor: phosphor(0.980, 0.840, 0.500),
            tsxPunctuationColor: phosphor(0.760, 0.910, 0.820),
            backgroundColor: phosphor(0.012, 0.078, 0.047),
            selectionColor: phosphor(0.490, 1, 0.702, 0.45),
            caretColor: phosphor(0.900, 1, 0.940),
            gutterBackgroundColor: phosphor(0.012, 0.078, 0.047)
        )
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
}

private func phosphor(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
}
