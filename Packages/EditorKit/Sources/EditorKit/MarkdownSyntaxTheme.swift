import AppKit
import MarkdownCore
import os

public enum MarkdownEditorTheme: String, CaseIterable, Codable, Identifiable, Sendable {
    case standard, graphite, glacierGlass = "glacier-glass", duskGlass = "dusk-glass", frostedGlass = "frosted-glass"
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

    /// The glass this theme draws behind the editor and the preview, if it is a glass theme.
    public var glass: GlassTheme? {
        switch self {
        case .standard, .graphite: nil
        case .glacierGlass: .glacier
        case .duskGlass: .dusk
        case .frostedGlass: .frosted
        }
    }

    /// The backdrop this theme asks for under the given accommodations.
    ///
    /// Increase Contrast drops the backdrop, because the theme's colors fall back to the
    /// standard theme's, background included. Reduce Transparency keeps the glass but makes
    /// it solid. Reduce Motion keeps the light still.
    public func backdrop(for accessibility: EditorThemeAccessibility) -> EditorThemeBackdrop {
        guard let glass, !accessibility.increaseContrast else { return .none }
        return .glass(glass, .init(animates: !accessibility.reduceMotion, isOpaque: accessibility.reduceTransparency))
    }
}

/// The macOS display accommodations that change how an editor theme is drawn.
public struct EditorThemeAccessibility: Equatable, Sendable {
    public var reduceMotion, reduceTransparency, increaseContrast: Bool
    public init(reduceMotion: Bool = false, reduceTransparency: Bool = false, increaseContrast: Bool = false) {
        self.reduceMotion = reduceMotion
        self.reduceTransparency = reduceTransparency
        self.increaseContrast = increaseContrast
    }

    @MainActor
    public static var current: EditorThemeAccessibility {
        let ws = NSWorkspace.shared
        return .init(
            reduceMotion: ws.accessibilityDisplayShouldReduceMotion,
            reduceTransparency: ws.accessibilityDisplayShouldReduceTransparency,
            increaseContrast: ws.accessibilityDisplayShouldIncreaseContrast
        )
    }
}

/// What the window draws behind the editor and the preview for an editor theme.
public enum EditorThemeBackdrop: Equatable, Sendable { case none, glass(GlassTheme, GlassBackdropView.Style) }

public extension GlassPalette.Variant {
    /// Dark for every dark appearance, including the high-contrast one; light otherwise.
    init(appearance: NSAppearance) {
        self = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }
}

/// Source editor color palette. All stored `NSColor` instances are immutable/dynamic and safe to share.
public struct MarkdownSyntaxTheme: @unchecked Sendable {
    public var textColor, mutedColor, headingColor, linkColor: NSColor
    public var codeColor, codeBackgroundColor, frontmatterColor, frontmatterBackgroundColor, listMarkerColor: NSColor
    public var tsxKeywordColor, tsxStringColor, tsxTagColor, tsxAttributeColor, tsxPunctuationColor: NSColor
    public var backgroundColor, selectionColor, caretColor: NSColor, gutterBackgroundColor: NSColor?

    public init(
        textColor: NSColor, mutedColor: NSColor, headingColor: NSColor, linkColor: NSColor,
        codeColor: NSColor, codeBackgroundColor: NSColor, frontmatterColor: NSColor,
        frontmatterBackgroundColor: NSColor, listMarkerColor: NSColor, tsxKeywordColor: NSColor,
        tsxStringColor: NSColor, tsxTagColor: NSColor, tsxAttributeColor: NSColor, tsxPunctuationColor: NSColor,
        backgroundColor: NSColor = .textBackgroundColor, selectionColor: NSColor = .selectedTextBackgroundColor,
        caretColor: NSColor = .textInsertionPointColor, gutterBackgroundColor: NSColor? = nil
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

    /// withAlphaComponent resolves the system color. Defer it until drawing, and reuse
    /// each provider so repeated highlights still compare equal.
    private static func controlBackground(alpha: CGFloat) -> NSColor {
        NSColor(name: nil) { app in
            var color = NSColor.controlBackgroundColor
            app.performAsCurrentDrawingAppearance { color = color.withAlphaComponent(alpha) }
            return color
        }
    }

    public static let standard = MarkdownSyntaxTheme(
        textColor: .labelColor, mutedColor: .secondaryLabelColor, headingColor: .labelColor, linkColor: .linkColor,
        codeColor: .systemPurple, codeBackgroundColor: controlBackground(alpha: 0.8),
        frontmatterColor: .systemTeal, frontmatterBackgroundColor: controlBackground(alpha: 0.6),
        listMarkerColor: .systemOrange, tsxKeywordColor: .systemPink, tsxStringColor: .systemGreen,
        tsxTagColor: .systemBlue, tsxAttributeColor: .systemTeal, tsxPunctuationColor: .secondaryLabelColor
    )

    public static let graphite = MarkdownSyntaxTheme(
        textColor: .labelColor, mutedColor: .tertiaryLabelColor, headingColor: .controlAccentColor,
        linkColor: .linkColor, codeColor: .systemIndigo, codeBackgroundColor: controlBackground(alpha: 0.7),
        frontmatterColor: .systemBrown, frontmatterBackgroundColor: controlBackground(alpha: 0.55),
        listMarkerColor: .systemGray, tsxKeywordColor: .systemPurple, tsxStringColor: .systemGreen,
        tsxTagColor: .systemBlue, tsxAttributeColor: .systemTeal, tsxPunctuationColor: .secondaryLabelColor
    )

    private static let glassGlacier = makeGlass(.glacier), glassDusk = makeGlass(.dusk)
    private static let glassFrosted = makeGlass(.frosted)

    public static func builtIn(_ theme: MarkdownEditorTheme) -> MarkdownSyntaxTheme {
        if let glassTheme = theme.glass { return glass(glassTheme) }
        return theme == .graphite ? graphite : standard
    }

    /// A glass theme's text colors (`GlassPalette`).
    ///
    /// The background is clear, so the `GlassBackdropView` the App places behind the editor
    /// shows through it and through the gutter. Under Increase Contrast every slot, the
    /// background included, is the standard theme's color, as for imported themes
    /// (project-reference.md §11); the App then shows no backdrop.
    ///
    /// The colors are made once per theme: equal attributes must stay identical objects so
    /// applying a highlight skips unchanged runs (project-reference.md §6.2).
    public static func glass(_ theme: GlassTheme) -> MarkdownSyntaxTheme {
        theme == .glacier ? glassGlacier : (theme == .dusk ? glassDusk : glassFrosted)
    }

    /// Records Increase Contrast for dynamic theme colors. The color provider reads the
    /// stored flag and does not call `NSWorkspace` or hop to the main thread.
    public static func noteAccessibilityIncreaseContrast(_ enabled: Bool) {
        EditorThemeDynamicColor.increaseContrast.withLock { $0 = enabled }
    }

    /// Resolves a validated custom theme using cached anonymous dynamic colors (zero global AppKit table leak).
    public static func resolving(
        _ document: CustomThemeDocument, builtIn fallback: MarkdownEditorTheme = .standard
    ) -> MarkdownSyntaxTheme {
        #if DEBUG
            EditorThemeResolutionProbe.count.withLock { $0 += 1 }
        #endif
        let base = builtIn(fallback), light = document.light.editor, dark = document.dark?.editor
        let darkOmitted = document.dark == nil
        let slot = { (key: String, color: NSColor) in
            EditorThemeDynamicColor.resolving(
                lightHex: light[key], darkHex: darkOmitted ? nil : dark?[key],
                darkPaletteOmitted: darkOmitted, builtIn: color
            )
        }
        let hasGutter = light["gutter"] != nil || (!darkOmitted && dark?["gutter"] != nil)
        return mapped(
            from: base, bg: slot("background", base.backgroundColor),
            gutter: hasGutter ? slot("gutter", base.backgroundColor) : nil
        ) { key, _, color in slot(key, color) }
    }

    private static func makeGlass(_ theme: GlassTheme) -> MarkdownSyntaxTheme {
        let lightTxt = GlassPalette.palette(for: theme, variant: .light).text
        let darkTxt = GlassPalette.palette(for: theme, variant: .dark).text
        let toNS = { (col: GlassRGBA) in NSColor(srgbRed: col.red, green: col.green, blue: col.blue, alpha: col.alpha) }
        let useBuiltIn = { EditorThemeDynamicColor.increaseContrast.withLock { $0 } }
        return mapped(
            from: standard, bg: NSColor(name: nil) { _ in useBuiltIn() ? standard.backgroundColor : .clear },
            gutter: nil
        ) { _, path, builtIn in
            let light = toNS(lightTxt[keyPath: path]), dark = toNS(darkTxt[keyPath: path])
            return NSColor(name: nil) {
                useBuiltIn() ? builtIn : (GlassPalette.Variant(appearance: $0) == .dark ? dark : light)
            }
        }
    }

    private static func mapped(
        from base: Self, bg: NSColor, gutter: NSColor?,
        _ pick: (String, KeyPath<GlassPalette.Text, GlassRGBA>, NSColor) -> NSColor
    ) -> Self {
        let fn = pick
        return Self(
            textColor: fn("text", \.text, base.textColor), mutedColor: fn("muted", \.muted, base.mutedColor),
            headingColor: fn("heading", \.heading, base.headingColor), linkColor: fn("link", \.link, base.linkColor),
            codeColor: fn("code", \.code, base.codeColor),
            codeBackgroundColor: fn("codeBackground", \.codeBackground, base.codeBackgroundColor),
            frontmatterColor: fn("frontmatter", \.frontmatter, base.frontmatterColor),
            frontmatterBackgroundColor: fn(
                "frontmatterBackground",
                \.frontmatterBackground,
                base.frontmatterBackgroundColor
            ),
            listMarkerColor: fn("listMarker", \.listMarker, base.listMarkerColor),
            tsxKeywordColor: fn("tsxKeyword", \.tsxKeyword, base.tsxKeywordColor),
            tsxStringColor: fn("tsxString", \.tsxString, base.tsxStringColor),
            tsxTagColor: fn("tsxTag", \.tsxTag, base.tsxTagColor),
            tsxAttributeColor: fn("tsxAttribute", \.tsxAttribute, base.tsxAttributeColor),
            tsxPunctuationColor: fn("tsxPunctuation", \.tsxPunctuation, base.tsxPunctuationColor),
            backgroundColor: bg, selectionColor: fn("selection", \.selection, base.selectionColor),
            caretColor: fn("caret", \.caret, base.caretColor), gutterBackgroundColor: gutter
        )
    }
}

enum EditorThemeDynamicColor {
    private struct CacheKey: Hashable {
        let lightHex, darkHex: String?, darkPaletteOmitted: Bool, builtInID: ObjectIdentifier
    }

    private struct CachedColor: @unchecked Sendable { let color: NSColor }
    /// Written on the main actor when preferences start and when the setting changes.
    /// A dynamic color can be resolved on any thread, so this is not read from `NSWorkspace`.
    static let increaseContrast = OSAllocatedUnfairLock(initialState: false)
    private static let cache = OSAllocatedUnfairLock(initialState: [CacheKey: CachedColor]())

    static func resolving(lightHex: String?, darkHex: String?, darkPaletteOmitted: Bool, builtIn: NSColor) -> NSColor {
        guard lightHex != nil || (!darkPaletteOmitted && darkHex != nil) else { return builtIn }
        let key = CacheKey(
            lightHex: lightHex, darkHex: darkHex, darkPaletteOmitted: darkPaletteOmitted,
            builtInID: ObjectIdentifier(builtIn)
        )
        if let cached = cache.withLock({ $0[key] }) { return cached.color }
        let light = lightHex.flatMap(color(hex:)), dark = darkHex.flatMap(color(hex:))
        let created = NSColor(name: nil) { app in
            if increaseContrast.withLock({ $0 }) { return builtIn }
            let isDark = app.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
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
        guard digits.count == 6 || digits.count == 8, let val = UInt32(digits, radix: 16) else { return nil }
        let sh = digits.count == 8 ? 8 : 0
        return NSColor(
            srgbRed: CGFloat((val >> (16 + sh)) & 0xFF) / 255, green: CGFloat((val >> (8 + sh)) & 0xFF) / 255,
            blue: CGFloat((val >> sh) & 0xFF) / 255, alpha: digits.count == 8 ? CGFloat(val & 0xFF) / 255 : 1
        )
    }
}

#if DEBUG
    enum EditorThemeResolutionProbe { static let count = OSAllocatedUnfairLock(initialState: 0) }
#endif
