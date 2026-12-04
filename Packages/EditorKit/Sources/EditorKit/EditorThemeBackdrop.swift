import AppKit

/// The macOS display accommodations that change how an editor theme is drawn.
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
        let workspace = NSWorkspace.shared
        return EditorThemeAccessibility(
            reduceMotion: workspace.accessibilityDisplayShouldReduceMotion,
            reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
            increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast
        )
    }
}

/// What the window draws behind the editor and the preview for an editor theme.
public enum EditorThemeBackdrop: Equatable, Sendable {
    /// The editor paints its own background; the preview keeps its own theme.
    case none
    /// `GlassBackdropView` showing this glass behind a transparent editor and preview.
    case glass(GlassTheme, GlassBackdropView.Style)
}

public extension MarkdownEditorTheme {
    /// The backdrop this theme asks for under the given accommodations.
    ///
    /// Increase Contrast drops the backdrop, because the theme's colors fall back to the
    /// standard theme's, background included. Reduce Transparency keeps the glass but makes
    /// it solid. Reduce Motion keeps the light still.
    func backdrop(for accessibility: EditorThemeAccessibility) -> EditorThemeBackdrop {
        guard let glass, !accessibility.increaseContrast else { return .none }
        return .glass(glass, GlassBackdropView.Style(
            animates: !accessibility.reduceMotion,
            isOpaque: accessibility.reduceTransparency
        ))
    }
}
