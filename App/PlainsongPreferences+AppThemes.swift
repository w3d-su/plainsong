import EditorKit
import Foundation

extension PlainsongPreferences {
    var activeAppTheme: AppThemeDefinition {
        AppThemeRegistry.definition(for: appThemeID)
    }

    var effectiveEditorSyntaxPreset: MarkdownEditorStylePreset? {
        activeAppTheme.editorSyntaxPreset
    }

    var effectiveEditorSyntaxTheme: MarkdownSyntaxTheme {
        if let preset = activeAppTheme.editorSyntaxPreset {
            return MarkdownSyntaxTheme.preset(preset)
        }
        return resolvedEditorSyntaxTheme
    }

    var effectiveEditorAppearanceID: String {
        "\(appThemeID.rawValue):\(editorAppearanceID)"
    }

    var effectivePreviewThemeIdentifier: String {
        if let base = activeAppTheme.previewThemeIdentifier {
            return themeAnimationsEnabled ? base : "\(base)-static"
        }
        return previewTheme.rawValue
    }

    var isEditorThemeOverriddenByAppTheme: Bool {
        activeAppTheme.editorSyntaxPreset != nil
    }

    var isPreviewThemeOverriddenByAppTheme: Bool {
        activeAppTheme.previewThemeIdentifier != nil
    }
}
