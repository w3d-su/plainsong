import EditorKit

extension PlainsongPreferences {
    /// ASCII Glass replaces the window's document background with its animated frosted
    /// backdrop and styles the preview to match. Every other theme only colors the editor.
    var drawsASCIIGlassBackdrop: Bool {
        editorTheme == .asciiGlass
    }

    /// The `data-theme` value the preview page receives. ASCII Glass follows the system
    /// appearance, because its glass does; the word `still` stops its CSS animations.
    var previewDocumentTheme: String {
        guard drawsASCIIGlassBackdrop else { return previewTheme.rawValue }
        return themeBackgroundAnimationEnabled ? "ascii-glass" : "ascii-glass still"
    }

    /// The appearance HTML and PDF export resolve to light or dark. ASCII Glass disables the
    /// Preview Appearance setting and follows the system, so its export does too.
    var exportPreviewTheme: PreviewTheme {
        drawsASCIIGlassBackdrop ? .system : previewTheme
    }
}
