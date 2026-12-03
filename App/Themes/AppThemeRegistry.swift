import EditorKit

enum AppThemeRegistry {
    private static let standardSwatch = AppThemeSwatch(
        light: AppThemeSwatchPalette(
            background: AppThemeSwatchColor(hex: 0xF5F5F7),
            surface: AppThemeSwatchColor(hex: 0xFFFFFF),
            accent: AppThemeSwatchColor(hex: 0x0F766E),
            secondaryAccent: AppThemeSwatchColor(hex: 0x0068DA),
            text: AppThemeSwatchColor(hex: 0x1D1D1F),
            border: AppThemeSwatchColor(hex: 0xD2D2D7)
        ),
        dark: AppThemeSwatchPalette(
            background: AppThemeSwatchColor(hex: 0x1E1E1E),
            surface: AppThemeSwatchColor(hex: 0x2A2A2C),
            accent: AppThemeSwatchColor(hex: 0x5EEAD4),
            secondaryAccent: AppThemeSwatchColor(hex: 0x419CFF),
            text: AppThemeSwatchColor(hex: 0xE3E3E5),
            border: AppThemeSwatchColor(hex: 0x48484A)
        )
    )

    private static let asciiFrostLightPalette = AppThemeSwatchPalette(
        background: AppThemeSwatchColor(hex: 0xE6F0F5),
        surface: AppThemeSwatchColor(hex: 0xF5FAFC, alpha: 0.86),
        accent: AppThemeSwatchColor(hex: 0x0F766E),
        secondaryAccent: AppThemeSwatchColor(hex: 0x0369A1),
        text: AppThemeSwatchColor(hex: 0x0F172A),
        border: AppThemeSwatchColor(hex: 0x0F172A, alpha: 0.16)
    )

    private static let asciiFrostDarkPalette = AppThemeSwatchPalette(
        background: AppThemeSwatchColor(hex: 0x070C12),
        surface: AppThemeSwatchColor(hex: 0x0D1520, alpha: 0.82),
        accent: AppThemeSwatchColor(hex: 0x5EEAD4),
        secondaryAccent: AppThemeSwatchColor(hex: 0x7DD3FC),
        text: AppThemeSwatchColor(hex: 0xE6F1F5),
        border: AppThemeSwatchColor(hex: 0xBAE6FD, alpha: 0.22)
    )

    private static let asciiFrostSwatch = AppThemeSwatch(
        light: asciiFrostLightPalette,
        dark: asciiFrostDarkPalette
    )

    private static let asciiFrostDarkSwatch = AppThemeSwatch(
        light: asciiFrostDarkPalette,
        dark: asciiFrostDarkPalette
    )

    private static let asciiFrostLightSwatch = AppThemeSwatch(
        light: asciiFrostLightPalette,
        dark: asciiFrostLightPalette
    )

    static let allThemes: [AppThemeDefinition] = [
        AppThemeDefinition(
            id: .standard,
            displayName: "Plainsong",
            subtitle: "Native macOS appearance",
            badgeGlyph: "⌘",
            shortBadge: "NATIVE",
            appearanceMode: .system,
            supportsAnimation: false,
            usesFrostedWindowChrome: false,
            usesASCIIChrome: false,
            editorSyntaxPreset: nil,
            previewThemeIdentifier: nil,
            swatch: standardSwatch
        ),
        AppThemeDefinition(
            id: .asciiFrost,
            displayName: "ASCII Frost",
            subtitle: "Adaptive frosted glass & living ASCII field",
            badgeGlyph: "◈",
            shortBadge: "ASCII·FROST",
            appearanceMode: .system,
            supportsAnimation: true,
            usesFrostedWindowChrome: true,
            usesASCIIChrome: true,
            editorSyntaxPreset: .asciiFrost,
            previewThemeIdentifier: "ascii-frost",
            swatch: asciiFrostSwatch
        ),
        AppThemeDefinition(
            id: .asciiFrostDark,
            displayName: "ASCII Frost · Obsidian",
            subtitle: "Smoked dark glass & cyan ASCII telemetry",
            badgeGlyph: "◆",
            shortBadge: "OBSIDIAN",
            appearanceMode: .dark,
            supportsAnimation: true,
            usesFrostedWindowChrome: true,
            usesASCIIChrome: true,
            editorSyntaxPreset: .asciiFrost,
            previewThemeIdentifier: "ascii-frost-dark",
            swatch: asciiFrostDarkSwatch
        ),
        AppThemeDefinition(
            id: .asciiFrostLight,
            displayName: "ASCII Frost · Glacier",
            subtitle: "Misted frost glass & blueprint ASCII grid",
            badgeGlyph: "◇",
            shortBadge: "GLACIER",
            appearanceMode: .light,
            supportsAnimation: true,
            usesFrostedWindowChrome: true,
            usesASCIIChrome: true,
            editorSyntaxPreset: .asciiFrost,
            previewThemeIdentifier: "ascii-frost-light",
            swatch: asciiFrostLightSwatch
        ),
    ]

    static func definition(for id: AppThemeID) -> AppThemeDefinition {
        allThemes.first { $0.id == id } ?? allThemes[0]
    }
}
