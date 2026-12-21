import AppKit

public enum MarkdownEditorTheme: String, CaseIterable, Codable, Identifiable, Sendable {
    case standard
    case graphite
    /// Frosted glass with cool blue and teal light under it (`GlassBackdropView`).
    case glacierGlass = "glacier-glass"
    /// Frosted glass with warm peach and rose light under it.
    case duskGlass = "dusk-glass"
    /// Frosted glass over the blur of what is behind the window, with no light of its own.
    case frostedGlass = "frosted-glass"

    public var id: String {
        rawValue
    }

    public var displayName: String {
        switch self {
        case .standard:
            "Plainsong"
        case .graphite:
            "Graphite"
        case .glacierGlass:
            "Glacier Glass"
        case .duskGlass:
            "Dusk Glass"
        case .frostedGlass:
            "Frosted Glass"
        }
    }

    /// The glass this theme draws behind the editor and the preview, if it is a glass theme.
    public var glass: GlassTheme? {
        switch self {
        case .standard, .graphite:
            nil
        case .glacierGlass:
            .glacier
        case .duskGlass:
            .dusk
        case .frostedGlass:
            .frosted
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

    private static let standardCodeBackground = controlBackground(alpha: 0.8)
    private static let standardFrontmatterBackground = controlBackground(alpha: 0.6)
    private static let graphiteCodeBackground = controlBackground(alpha: 0.7)
    private static let graphiteFrontmatterBackground = controlBackground(alpha: 0.55)

    /// withAlphaComponent resolves the system color. Defer it until drawing, and reuse
    /// each provider so repeated highlights still compare equal.
    private static func controlBackground(alpha: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            var color = NSColor.controlBackgroundColor
            appearance.performAsCurrentDrawingAppearance {
                color = color.withAlphaComponent(alpha)
            }
            return color
        }
    }

    public static var standard: MarkdownSyntaxTheme {
        MarkdownSyntaxTheme(
            textColor: .labelColor,
            mutedColor: .secondaryLabelColor,
            headingColor: .labelColor,
            linkColor: .linkColor,
            codeColor: .systemPurple,
            codeBackgroundColor: standardCodeBackground,
            frontmatterColor: .systemTeal,
            frontmatterBackgroundColor: standardFrontmatterBackground,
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
        case .glacierGlass:
            glass(.glacier)
        case .duskGlass:
            glass(.dusk)
        case .frostedGlass:
            glass(.frosted)
        }
    }

    public static var graphite: MarkdownSyntaxTheme {
        MarkdownSyntaxTheme(
            textColor: .labelColor,
            mutedColor: .tertiaryLabelColor,
            headingColor: .controlAccentColor,
            linkColor: .linkColor,
            codeColor: .systemIndigo,
            codeBackgroundColor: graphiteCodeBackground,
            frontmatterColor: .systemBrown,
            frontmatterBackgroundColor: graphiteFrontmatterBackground,
            listMarkerColor: .systemGray,
            tsxKeywordColor: .systemPurple,
            tsxStringColor: .systemGreen,
            tsxTagColor: .systemBlue,
            tsxAttributeColor: .systemTeal,
            tsxPunctuationColor: .secondaryLabelColor
        )
    }
}
