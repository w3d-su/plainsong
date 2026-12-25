import AppKit
import MarkdownCore
import os

public enum MarkdownEditorTheme: String, CaseIterable, Codable, Identifiable, Sendable {
    case standard
    case graphite
    case glacierGlass = "glacier-glass"
    case duskGlass = "dusk-glass"
    case frostedGlass = "frosted-glass"

    public var id: String {
        rawValue
    }

    public var displayName: String {
        switch self {
        case .standard: "Plainsong"
        case .graphite: "Graphite"
        case .glacierGlass: "Glacier Glass"
        case .duskGlass: "Dusk Glass"
        case .frostedGlass: "Frosted Glass"
        }
    }

    public var glass: GlassTheme? {
        switch self {
        case .standard, .graphite: nil
        case .glacierGlass: .glacier
        case .duskGlass: .dusk
        case .frostedGlass: .frosted
        }
    }

    public func backdrop(for accessibility: EditorThemeAccessibility) -> EditorThemeBackdrop {
        guard let glass, !accessibility.increaseContrast else { return .none }
        return .glass(glass, GlassBackdropView.Style(
            animates: !accessibility.reduceMotion, isOpaque: accessibility.reduceTransparency
        ))
    }
}

public struct EditorThemeAccessibility: Equatable, Sendable {
    public var reduceMotion: Bool
    public var reduceTransparency: Bool
    public var increaseContrast: Bool

    public init(reduceMotion: Bool = false, reduceTransparency: Bool = false, increaseContrast: Bool = false) {
        self.reduceMotion = reduceMotion
        self.reduceTransparency = reduceTransparency
        self.increaseContrast = increaseContrast
    }

    @MainActor
    public static var current: EditorThemeAccessibility {
        let ws = NSWorkspace.shared
        return EditorThemeAccessibility(
            reduceMotion: ws.accessibilityDisplayShouldReduceMotion,
            reduceTransparency: ws.accessibilityDisplayShouldReduceTransparency,
            increaseContrast: ws.accessibilityDisplayShouldIncreaseContrast
        )
    }
}

public enum EditorThemeBackdrop: Equatable, Sendable {
    case none
    case glass(GlassTheme, GlassBackdropView.Style)
}

public extension GlassPalette.Variant {
    init(appearance: NSAppearance) {
        self = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }
}

/// Source editor color palette. All stored `NSColor` instances are immutable/dynamic and safe to share.
public struct MarkdownSyntaxTheme: @unchecked Sendable {
    public var textColor, mutedColor, headingColor, linkColor: NSColor
    public var codeColor, codeBackgroundColor, frontmatterColor, frontmatterBackgroundColor, listMarkerColor: NSColor
    public var tsxKeywordColor, tsxStringColor, tsxTagColor, tsxAttributeColor, tsxPunctuationColor: NSColor
    public var backgroundColor, selectionColor, caretColor: NSColor
    public var gutterBackgroundColor: NSColor?

    public init(
        textColor: NSColor, mutedColor: NSColor, headingColor: NSColor, linkColor: NSColor,
        codeColor: NSColor, codeBackgroundColor: NSColor, frontmatterColor: NSColor,
        frontmatterBackgroundColor: NSColor, listMarkerColor: NSColor,
        tsxKeywordColor: NSColor, tsxStringColor: NSColor, tsxTagColor: NSColor,
        tsxAttributeColor: NSColor, tsxPunctuationColor: NSColor,
        backgroundColor: NSColor = .textBackgroundColor,
        selectionColor: NSColor = .selectedTextBackgroundColor,
        caretColor: NSColor = .textInsertionPointColor,
        gutterBackgroundColor: NSColor? = nil
    ) {
        self.textColor = textColor; self.mutedColor = mutedColor
        self.headingColor = headingColor; self.linkColor = linkColor
        self.codeColor = codeColor; self.codeBackgroundColor = codeBackgroundColor
        self.frontmatterColor = frontmatterColor; self.frontmatterBackgroundColor = frontmatterBackgroundColor
        self.listMarkerColor = listMarkerColor; self.tsxKeywordColor = tsxKeywordColor
        self.tsxStringColor = tsxStringColor; self.tsxTagColor = tsxTagColor
        self.tsxAttributeColor = tsxAttributeColor; self.tsxPunctuationColor = tsxPunctuationColor
        self.backgroundColor = backgroundColor; self.selectionColor = selectionColor
        self.caretColor = caretColor; self.gutterBackgroundColor = gutterBackgroundColor
    }

    private static let standardCodeBackground = controlBackground(alpha: 0.8)
    private static let standardFrontmatterBackground = controlBackground(alpha: 0.6)
    private static let graphiteCodeBackground = controlBackground(alpha: 0.7)
    private static let graphiteFrontmatterBackground = controlBackground(alpha: 0.55)

    private static func controlBackground(alpha: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            var color = NSColor.controlBackgroundColor
            appearance.performAsCurrentDrawingAppearance { color = color.withAlphaComponent(alpha) }
            return color
        }
    }

    public static let standard = MarkdownSyntaxTheme(
        textColor: .labelColor, mutedColor: .secondaryLabelColor, headingColor: .labelColor,
        linkColor: .linkColor, codeColor: .systemPurple, codeBackgroundColor: standardCodeBackground,
        frontmatterColor: .systemTeal, frontmatterBackgroundColor: standardFrontmatterBackground,
        listMarkerColor: .systemOrange, tsxKeywordColor: .systemPink, tsxStringColor: .systemGreen,
        tsxTagColor: .systemBlue, tsxAttributeColor: .systemTeal, tsxPunctuationColor: .secondaryLabelColor
    )

    public static let graphite = MarkdownSyntaxTheme(
        textColor: .labelColor, mutedColor: .tertiaryLabelColor, headingColor: .controlAccentColor,
        linkColor: .linkColor, codeColor: .systemIndigo, codeBackgroundColor: graphiteCodeBackground,
        frontmatterColor: .systemBrown, frontmatterBackgroundColor: graphiteFrontmatterBackground,
        listMarkerColor: .systemGray, tsxKeywordColor: .systemPurple, tsxStringColor: .systemGreen,
        tsxTagColor: .systemBlue, tsxAttributeColor: .systemTeal, tsxPunctuationColor: .secondaryLabelColor
    )

    public static func builtIn(_ theme: MarkdownEditorTheme) -> MarkdownSyntaxTheme {
        switch theme {
        case .standard: standard
        case .graphite: graphite
        case .glacierGlass: glass(.glacier)
        case .duskGlass: glass(.dusk)
        case .frostedGlass: glass(.frosted)
        }
    }

    public static func glass(_ theme: GlassTheme) -> MarkdownSyntaxTheme {
        GlassSyntaxColors.theme(theme)
    }

    public static func noteAccessibilityIncreaseContrast(_ enabled: Bool) {
        EditorThemeDynamicColor.increaseContrast.withLock { $0 = enabled }
    }

    /// Resolves a validated custom theme using cached anonymous dynamic colors (zero global AppKit table leak).
    public static func resolving(
        _ document: CustomThemeDocument,
        builtIn fallback: MarkdownEditorTheme = .standard
    ) -> MarkdownSyntaxTheme {
        #if DEBUG
            EditorThemeResolutionProbe.recordResolve()
        #endif
        let base = MarkdownSyntaxTheme.builtIn(fallback)
        let light = document.light.editor
        let dark = document.dark?.editor
        let darkOmitted = document.dark == nil

        func slot(_ key: String, builtIn color: NSColor) -> NSColor {
            EditorThemeDynamicColor.resolving(
                lightHex: light[key], darkHex: darkOmitted ? nil : dark?[key],
                darkPaletteOmitted: darkOmitted, builtIn: color
            )
        }

        let specifiesGutter = light["gutter"] != nil || (!darkOmitted && dark?["gutter"] != nil)
        return MarkdownSyntaxTheme(
            textColor: slot("text", builtIn: base.textColor),
            mutedColor: slot("muted", builtIn: base.mutedColor),
            headingColor: slot("heading", builtIn: base.headingColor),
            linkColor: slot("link", builtIn: base.linkColor),
            codeColor: slot("code", builtIn: base.codeColor),
            codeBackgroundColor: slot("codeBackground", builtIn: base.codeBackgroundColor),
            frontmatterColor: slot("frontmatter", builtIn: base.frontmatterColor),
            frontmatterBackgroundColor: slot("frontmatterBackground", builtIn: base.frontmatterBackgroundColor),
            listMarkerColor: slot("listMarker", builtIn: base.listMarkerColor),
            tsxKeywordColor: slot("tsxKeyword", builtIn: base.tsxKeywordColor),
            tsxStringColor: slot("tsxString", builtIn: base.tsxStringColor),
            tsxTagColor: slot("tsxTag", builtIn: base.tsxTagColor),
            tsxAttributeColor: slot("tsxAttribute", builtIn: base.tsxAttributeColor),
            tsxPunctuationColor: slot("tsxPunctuation", builtIn: base.tsxPunctuationColor),
            backgroundColor: slot("background", builtIn: base.backgroundColor),
            selectionColor: slot("selection", builtIn: base.selectionColor),
            caretColor: slot("caret", builtIn: base.caretColor),
            gutterBackgroundColor: specifiesGutter ? slot("gutter", builtIn: base.backgroundColor) : nil
        )
    }
}

enum GlassSyntaxColors {
    static let glacier = make(.glacier)
    static let dusk = make(.dusk)
    static let frosted = make(.frosted)

    static func theme(_ theme: GlassTheme) -> MarkdownSyntaxTheme {
        switch theme {
        case .glacier: glacier
        case .dusk: dusk
        case .frosted: frosted
        }
    }

    static var usesBuiltInColors: Bool {
        EditorThemeDynamicColor.increaseContrast.withLock { $0 }
    }

    private static func make(_ theme: GlassTheme) -> MarkdownSyntaxTheme {
        let std = MarkdownSyntaxTheme.standard
        func color(_ slot: KeyPath<GlassPalette.Text, GlassRGBA>, builtIn: NSColor) -> NSColor {
            let light = nsColor(GlassPalette.palette(for: theme, variant: .light).text[keyPath: slot])
            let dark = nsColor(GlassPalette.palette(for: theme, variant: .dark).text[keyPath: slot])
            return NSColor(name: nil) { appearance in
                usesBuiltInColors ? builtIn : (GlassPalette.Variant(appearance: appearance) == .dark ? dark : light)
            }
        }
        return MarkdownSyntaxTheme(
            textColor: color(\.text, builtIn: std.textColor),
            mutedColor: color(\.muted, builtIn: std.mutedColor),
            headingColor: color(\.heading, builtIn: std.headingColor),
            linkColor: color(\.link, builtIn: std.linkColor),
            codeColor: color(\.code, builtIn: std.codeColor),
            codeBackgroundColor: color(\.codeBackground, builtIn: std.codeBackgroundColor),
            frontmatterColor: color(\.frontmatter, builtIn: std.frontmatterColor),
            frontmatterBackgroundColor: color(\.frontmatterBackground, builtIn: std.frontmatterBackgroundColor),
            listMarkerColor: color(\.listMarker, builtIn: std.listMarkerColor),
            tsxKeywordColor: color(\.tsxKeyword, builtIn: std.tsxKeywordColor),
            tsxStringColor: color(\.tsxString, builtIn: std.tsxStringColor),
            tsxTagColor: color(\.tsxTag, builtIn: std.tsxTagColor),
            tsxAttributeColor: color(\.tsxAttribute, builtIn: std.tsxAttributeColor),
            tsxPunctuationColor: color(\.tsxPunctuation, builtIn: std.tsxPunctuationColor),
            backgroundColor: NSColor(name: nil) { _ in usesBuiltInColors ? std.backgroundColor : .clear },
            selectionColor: color(\.selection, builtIn: std.selectionColor),
            caretColor: color(\.caret, builtIn: std.caretColor),
            gutterBackgroundColor: nil
        )
    }

    private static func nsColor(_ rgba: GlassRGBA) -> NSColor {
        NSColor(srgbRed: rgba.red, green: rgba.green, blue: rgba.blue, alpha: rgba.alpha)
    }
}

enum EditorThemeDynamicColor {
    private struct CacheKey: Hashable {
        let lightHex: String?
        let darkHex: String?
        let darkPaletteOmitted: Bool
        let builtInID: ObjectIdentifier
    }

    private struct CachedColor: @unchecked Sendable { let color: NSColor }

    static let increaseContrast = OSAllocatedUnfairLock(initialState: false)
    private static let cache = OSAllocatedUnfairLock(initialState: [CacheKey: CachedColor]())

    static func resolving(
        lightHex: String?, darkHex: String?, darkPaletteOmitted: Bool, builtIn: NSColor
    ) -> NSColor {
        guard lightHex != nil || (!darkPaletteOmitted && darkHex != nil) else { return builtIn }
        let key = CacheKey(
            lightHex: lightHex, darkHex: darkHex,
            darkPaletteOmitted: darkPaletteOmitted, builtInID: ObjectIdentifier(builtIn)
        )
        if let cached = cache.withLock({ $0[key] }) { return cached.color }
        let light = lightHex.flatMap(color(hex:))
        let dark = darkHex.flatMap(color(hex:))
        // Bounded-cache anonymous dynamic color: never leaks into AppKit's permanent global name table.
        let created = NSColor(name: nil) { appearance in
            if EditorThemeDynamicColor.increaseContrast.withLock({ $0 }) { return builtIn }
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark ? ((darkPaletteOmitted || dark == nil) ? builtIn : (dark ?? builtIn)) : (light ?? builtIn)
        }
        let boxed = CachedColor(color: created)
        cache.withLock { map in
            if map.count > 256 { map.removeAll() }
            map[key] = boxed
        }
        return created
    }

    static func color(hex: String) -> NSColor? {
        let digits = hex.dropFirst()
        guard digits.count == 6 || digits.count == 8, let value = UInt32(digits, radix: 16) else { return nil }
        let shift = digits.count == 8 ? 8 : 0
        return NSColor(
            srgbRed: CGFloat((value >> (16 + shift)) & 0xFF) / 255,
            green: CGFloat((value >> (8 + shift)) & 0xFF) / 255,
            blue: CGFloat((value >> shift) & 0xFF) / 255,
            alpha: digits.count == 8 ? CGFloat(value & 0xFF) / 255 : 1
        )
    }
}

enum EditorSyntaxThemeChrome {
    @MainActor
    static func apply(
        _ theme: MarkdownSyntaxTheme, showsLineNumbers: Bool, font: NSFont, to textView: MarkdownSTTextView
    ) {
        if textView.backgroundColor != theme.backgroundColor { textView.backgroundColor = theme.backgroundColor }
        if textView.insertionPointColor != theme.caretColor { textView.insertionPointColor = theme.caretColor }
        if textView.editorSelectionColor != theme
            .selectionColor { textView.editorSelectionColor = theme.selectionColor }
        textView.setLineNumberGutterStyle(.init(showing: showsLineNumbers, syntaxTheme: theme, font: font))
    }
}

#if DEBUG
    enum EditorThemeResolutionProbe {
        static let count = OSAllocatedUnfairLock(initialState: 0)
        static func recordResolve() {
            count.withLock { $0 += 1 }
        }
    }
#endif
