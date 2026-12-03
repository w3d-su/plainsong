import EditorKit

extension PlainsongPreferences {
    /// ASCII Glass replaces the document column's background with the animated frosted
    /// backdrop and styles the preview to match. Every other theme only colors the editor.
    var drawsASCIIGlassBackdrop: Bool {
        editorTheme == .asciiGlass
    }

    /// The `data-theme` value the preview page receives. ASCII Glass follows the system
    /// appearance because its glass does; the word `still` stops the page's own CSS
    /// animations (the native backdrop has its own motion policy).
    var previewDocumentTheme: String {
        guard drawsASCIIGlassBackdrop else { return previewTheme.rawValue }
        return themeBackgroundAnimationEnabled ? "ascii-glass" : "ascii-glass still"
    }
}
