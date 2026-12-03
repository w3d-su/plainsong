import AppKit
import EditorKit
import SwiftUI

enum AppThemeID: String, CaseIterable, Codable, Identifiable, Sendable {
    case standard = "default"
    case asciiFrost = "ascii-frost"
    case asciiFrostDark = "ascii-frost-dark"
    case asciiFrostLight = "ascii-frost-light"

    var id: String {
        rawValue
    }

    var isASCIIFrostFamily: Bool {
        self != .standard
    }
}

enum AppThemeAppearanceMode: Equatable, Sendable {
    case system
    case dark
    case light
}

struct AppThemeSwatchColor: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    init(hex: UInt32, alpha: Double = 1.0) {
        red = Double((hex >> 16) & 0xFF) / 255
        green = Double((hex >> 8) & 0xFF) / 255
        blue = Double(hex & 0xFF) / 255
        self.alpha = alpha
    }

    var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }
}

struct AppThemeSwatchPalette: Equatable, Sendable {
    let background: AppThemeSwatchColor
    let surface: AppThemeSwatchColor
    let accent: AppThemeSwatchColor
    let secondaryAccent: AppThemeSwatchColor
    let text: AppThemeSwatchColor
    let border: AppThemeSwatchColor
}

struct AppThemeSwatch: Equatable, Sendable {
    let light: AppThemeSwatchPalette
    let dark: AppThemeSwatchPalette

    func palette(
        for colorScheme: ColorScheme,
        appearanceMode: AppThemeAppearanceMode
    ) -> AppThemeSwatchPalette {
        switch appearanceMode {
        case .dark:
            dark
        case .light:
            light
        case .system:
            colorScheme == .dark ? dark : light
        }
    }
}

struct AppThemeDefinition: Equatable, Sendable {
    let id: AppThemeID
    let displayName: String
    let subtitle: String
    let badgeGlyph: String
    let shortBadge: String
    let appearanceMode: AppThemeAppearanceMode
    let supportsAnimation: Bool
    let usesFrostedWindowChrome: Bool
    let usesASCIIChrome: Bool
    let editorSyntaxPreset: MarkdownEditorStylePreset?
    let previewThemeIdentifier: String?
    let swatch: AppThemeSwatch

    var preferredColorScheme: ColorScheme? {
        switch appearanceMode {
        case .system:
            nil
        case .dark:
            .dark
        case .light:
            .light
        }
    }

    var preferredNSAppearanceName: NSAppearance.Name? {
        switch appearanceMode {
        case .system:
            nil
        case .dark:
            .darkAqua
        case .light:
            .aqua
        }
    }

    var isStandard: Bool {
        id == .standard
    }

    static var standard: AppThemeDefinition {
        AppThemeRegistry.definition(for: .standard)
    }
}
