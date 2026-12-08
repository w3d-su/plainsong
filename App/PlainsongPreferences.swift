import AppKit
import Combine
import EditorKit
import Foundation
import MarkdownCore
import PreviewKit
import WorkspaceKit

@MainActor
final class PlainsongPreferences: ObservableObject {
    enum PreviewTheme: String, CaseIterable, Identifiable {
        case system
        case light
        case dark

        var id: String {
            rawValue
        }

        var displayName: String {
            switch self {
            case .system:
                // Follows `appAppearance`, which is the macOS setting unless it is overridden.
                "Automatic"
            case .light:
                "Light"
            case .dark:
                "Dark"
            }
        }
    }

    enum DefaultFileExtension: String, CaseIterable, Identifiable {
        case md
        case mdx

        var id: String {
            rawValue
        }

        var displayName: String {
            ".\(rawValue)"
        }
    }

    static let defaultAutosaveIntervalSeconds = 1.0
    static let defaultAssetFolderRelativePath = "assets"
    static let minimumAutosaveIntervalSeconds = 0.5
    static let maximumAutosaveIntervalSeconds = 30.0
    static let minimumEditorFontSize = 10.0
    static let maximumEditorFontSize = 24.0

    @Published private(set) var defaultFolderURL: URL?
    @Published private(set) var autosaveIntervalSeconds: Double
    @Published private(set) var appAppearance: AppAppearance
    @Published private(set) var editorFontName: String
    @Published private(set) var editorFontSize: Double
    @Published private(set) var showsLineNumbers: Bool
    @Published private(set) var typewriterSyncEnabled: Bool
    @Published private(set) var editorTheme: MarkdownEditorTheme
    @Published private(set) var editorThemeIdentifier: String
    @Published private(set) var importedEditorThemes: [CustomThemeDocument]
    @Published private(set) var resolvedEditorSyntaxTheme: MarkdownSyntaxTheme
    @Published private(set) var editorThemeFallbackNotice: String?
    /// Reduce Motion, Reduce Transparency and Increase Contrast, which change how the
    /// selected theme's backdrop is drawn (`themeBackdrop`).
    @Published private(set) var themeAccessibility: EditorThemeAccessibility
    @Published private(set) var previewTheme: PreviewTheme
    @Published private(set) var allowsRemoteImages: Bool
    /// How the preview, HTML and PDF export, and Print show a single line break inside a
    /// paragraph (project-reference.md §11). Never changes the source or the editor.
    @Published private(set) var previewLineBreaks: PreviewLineBreaks
    /// Development switch for editing text in the preview
    /// (`docs/preview-text-editing-design.md`). It has no Settings control until its gates
    /// are checked: `defaults write <bundle id> Plainsong.development.previewTextEditing -bool YES`.
    let previewTextEditingEnabled: Bool
    @Published private(set) var experimentalWYSIWYGEnabled: Bool
    @Published private(set) var assetFolderRelativePath: String
    @Published private(set) var defaultFileExtension: DefaultFileExtension

    var onChange: (() -> Void)?
    var confirmEditorThemeReplacement: (String, String) -> Bool
    var revealEditorThemeFile: (URL) -> Void

    let userDefaults: UserDefaults
    let editorThemeLibrary: EditorThemeLibrary
    var editorThemeRevision = 0
    var editorThemeContrastObservation: EditorThemeContrastObservation?

    init(
        userDefaults: UserDefaults = .standard,
        editorThemeLibrary: EditorThemeLibrary = .production()
    ) {
        self.userDefaults = userDefaults
        self.editorThemeLibrary = editorThemeLibrary
        confirmEditorThemeReplacement = { identifier, name in
            CustomThemeReplacePrompt.confirm(identifier: identifier, name: name)
        }
        revealEditorThemeFile = { url in
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        defaultFolderURL = Self.resolveDefaultFolderURL(from: userDefaults)
        autosaveIntervalSeconds = Self.clampedAutosaveInterval(
            userDefaults.object(forKey: Keys.autosaveIntervalSeconds) as? Double
                ?? Self.defaultAutosaveIntervalSeconds
        )
        appAppearance = userDefaults.string(forKey: Keys.appAppearance)
            .flatMap(AppAppearance.init(rawValue:)) ?? .system
        editorFontName = userDefaults.string(forKey: Keys.editorFontName)
            ?? MarkdownSyntaxHighlighter.systemMonospacedFontName
        editorFontSize = Self.clampedEditorFontSize(
            userDefaults.object(forKey: Keys.editorFontSize) as? Double
                ?? Double(MarkdownSyntaxHighlighter.defaultFont.pointSize)
        )
        showsLineNumbers = userDefaults.object(forKey: Keys.showsLineNumbers) as? Bool ?? true
        typewriterSyncEnabled = userDefaults.object(forKey: Keys.typewriterSyncEnabled) as? Bool ?? true
        let storedTheme = StoredEditorTheme.load(
            library: editorThemeLibrary,
            identifier: userDefaults.string(forKey: Keys.editorTheme)
        )
        importedEditorThemes = storedTheme.themes
        editorThemeIdentifier = storedTheme.identifier
        editorTheme = storedTheme.theme
        resolvedEditorSyntaxTheme = storedTheme.syntaxTheme
        editorThemeFallbackNotice = storedTheme.notice
        themeAccessibility = EditorThemeAccessibility.current
        previewTheme = userDefaults.string(forKey: Keys.previewTheme)
            .flatMap(PreviewTheme.init(rawValue:)) ?? .system
        allowsRemoteImages = userDefaults.object(forKey: Keys.allowsRemoteImages) as? Bool ?? false
        previewLineBreaks = userDefaults.string(forKey: Keys.previewLineBreaks)
            .flatMap(PreviewLineBreaks.init(rawValue:)) ?? .standard
        previewTextEditingEnabled = userDefaults.object(forKey: Keys.previewTextEditingEnabled) as? Bool ?? false
        experimentalWYSIWYGEnabled = userDefaults.object(forKey: Keys.experimentalWYSIWYGEnabled) as? Bool ?? false
        assetFolderRelativePath = Self.normalizedAssetFolder(
            userDefaults.string(forKey: Keys.assetFolderRelativePath)
                ?? Self.defaultAssetFolderRelativePath
        )
        defaultFileExtension = userDefaults.string(forKey: Keys.defaultFileExtension)
            .flatMap(DefaultFileExtension.init(rawValue:)) ?? .md
        observeEditorThemeAccessibilityChanges()
    }

    var editorFont: NSFont {
        MarkdownSyntaxHighlighter.editorFont(named: editorFontName, size: CGFloat(editorFontSize))
    }

    var editorAppearanceID: String {
        "\(editorThemeIdentifier)#\(editorThemeRevision):\(editorFontName):\(editorFontSize)"
    }

    func setDefaultFolderURL(_ url: URL?) throws {
        guard let url else {
            userDefaults.removeObject(forKey: Keys.defaultFolderBookmarkData)
            defaultFolderURL = nil
            notifyDidChange()
            return
        }

        let standardizedURL = url.standardizedFileURL
        let bookmarkData = try SecurityScopedAccess.withAccess(to: standardizedURL) {
            try standardizedURL.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        }
        userDefaults.set(bookmarkData, forKey: Keys.defaultFolderBookmarkData)
        defaultFolderURL = standardizedURL
        notifyDidChange()
    }

    func setAutosaveIntervalSeconds(_ seconds: Double) {
        let clamped = Self.clampedAutosaveInterval(seconds)
        guard autosaveIntervalSeconds != clamped else { return }

        autosaveIntervalSeconds = clamped
        userDefaults.set(clamped, forKey: Keys.autosaveIntervalSeconds)
        notifyDidChange()
    }

    func setAppAppearance(_ appearance: AppAppearance) {
        guard appAppearance != appearance else { return }

        appAppearance = appearance
        userDefaults.set(appearance.rawValue, forKey: Keys.appAppearance)
        notifyDidChange()
    }

    func setEditorFontName(_ fontName: String) {
        let normalized = fontName.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = normalized.isEmpty ? MarkdownSyntaxHighlighter.systemMonospacedFontName : normalized
        guard editorFontName != next else { return }

        editorFontName = next
        userDefaults.set(next, forKey: Keys.editorFontName)
        notifyDidChange()
    }

    func setEditorFontSize(_ fontSize: Double) {
        let clamped = Self.clampedEditorFontSize(fontSize)
        guard editorFontSize != clamped else { return }

        editorFontSize = clamped
        userDefaults.set(clamped, forKey: Keys.editorFontSize)
        notifyDidChange()
    }

    func setShowsLineNumbers(_ showsLineNumbers: Bool) {
        guard self.showsLineNumbers != showsLineNumbers else { return }

        self.showsLineNumbers = showsLineNumbers
        userDefaults.set(showsLineNumbers, forKey: Keys.showsLineNumbers)
        notifyDidChange()
    }

    func setTypewriterSyncEnabled(_ isEnabled: Bool) {
        guard typewriterSyncEnabled != isEnabled else { return }

        typewriterSyncEnabled = isEnabled
        userDefaults.set(isEnabled, forKey: Keys.typewriterSyncEnabled)
        notifyDidChange()
    }

    func setEditorTheme(_ theme: MarkdownEditorTheme) {
        guard editorTheme != theme || editorThemeIdentifier != theme.rawValue else { return }
        applyEditorThemeSelection(
            identifier: theme.rawValue,
            theme: theme,
            syntaxTheme: .builtIn(theme),
            notice: nil
        )
    }

    func applyEditorThemeSelection(
        identifier: String,
        theme: MarkdownEditorTheme,
        syntaxTheme: MarkdownSyntaxTheme,
        notice: String?
    ) {
        editorTheme = theme
        editorThemeIdentifier = identifier
        resolvedEditorSyntaxTheme = syntaxTheme
        editorThemeFallbackNotice = notice
        editorThemeRevision &+= 1
        userDefaults.set(identifier, forKey: Keys.editorTheme)
        notifyDidChange()
    }

    func setImportedEditorThemes(_ themes: [CustomThemeDocument]) {
        importedEditorThemes = themes
    }

    func clearEditorThemeFallbackNotice() {
        editorThemeFallbackNotice = nil
    }

    func setThemeAccessibility(_ accessibility: EditorThemeAccessibility) {
        guard themeAccessibility != accessibility else { return }
        themeAccessibility = accessibility
        notifyDidChange()
    }

    func setPreviewTheme(_ theme: PreviewTheme) {
        guard previewTheme != theme else { return }

        previewTheme = theme
        userDefaults.set(theme.rawValue, forKey: Keys.previewTheme)
        notifyDidChange()
    }

    func setAllowsRemoteImages(_ allowsRemoteImages: Bool) {
        guard self.allowsRemoteImages != allowsRemoteImages else { return }

        self.allowsRemoteImages = allowsRemoteImages
        userDefaults.set(allowsRemoteImages, forKey: Keys.allowsRemoteImages)
        notifyDidChange()
    }

    func setPreviewLineBreaks(_ lineBreaks: PreviewLineBreaks) {
        guard previewLineBreaks != lineBreaks else { return }

        previewLineBreaks = lineBreaks
        userDefaults.set(lineBreaks.rawValue, forKey: Keys.previewLineBreaks)
        notifyDidChange()
    }

    func setExperimentalWYSIWYGEnabled(_ isEnabled: Bool) {
        guard experimentalWYSIWYGEnabled != isEnabled else { return }

        experimentalWYSIWYGEnabled = isEnabled
        userDefaults.set(isEnabled, forKey: Keys.experimentalWYSIWYGEnabled)
        notifyDidChange()
    }

    func setAssetFolderRelativePath(_ path: String) {
        let normalized = Self.normalizedAssetFolder(path)
        guard assetFolderRelativePath != normalized else { return }

        assetFolderRelativePath = normalized
        userDefaults.set(normalized, forKey: Keys.assetFolderRelativePath)
        notifyDidChange()
    }

    func setDefaultFileExtension(_ fileExtension: DefaultFileExtension) {
        guard defaultFileExtension != fileExtension else { return }

        defaultFileExtension = fileExtension
        userDefaults.set(fileExtension.rawValue, forKey: Keys.defaultFileExtension)
        notifyDidChange()
    }

    func notifyDidChange() {
        onChange?()
    }

    private static func clampedAutosaveInterval(_ seconds: Double) -> Double {
        min(max(seconds, minimumAutosaveIntervalSeconds), maximumAutosaveIntervalSeconds)
    }

    private static func clampedEditorFontSize(_ size: Double) -> Double {
        min(max(size, minimumEditorFontSize), maximumEditorFontSize)
    }

    private static func normalizedAssetFolder(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultAssetFolderRelativePath : trimmed
    }

    private static func resolveDefaultFolderURL(from userDefaults: UserDefaults) -> URL? {
        guard let bookmarkData = userDefaults.data(forKey: Keys.defaultFolderBookmarkData) else {
            return nil
        }

        var isStale = false
        return try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ).standardizedFileURL
    }

    enum Keys {
        static let defaultFolderBookmarkData = "Plainsong.settings.defaultFolderBookmark"
        static let autosaveIntervalSeconds = "Plainsong.settings.autosaveIntervalSeconds"
        static let appAppearance = "Plainsong.settings.appAppearance"
        static let editorFontName = "Plainsong.settings.editorFontName"
        static let editorFontSize = "Plainsong.settings.editorFontSize"
        static let showsLineNumbers = "Plainsong.settings.showsLineNumbers"
        static let typewriterSyncEnabled = "Plainsong.settings.typewriterSyncEnabled"
        static let editorTheme = "Plainsong.settings.editorTheme"
        static let previewTheme = "Plainsong.settings.previewTheme"
        static let allowsRemoteImages = "Plainsong.settings.allowsRemoteImages"
        static let previewLineBreaks = "Plainsong.settings.previewLineBreaks"
        static let previewTextEditingEnabled = "Plainsong.development.previewTextEditing"
        static let experimentalWYSIWYGEnabled = "Plainsong.settings.experimentalWYSIWYGEnabled"
        static let assetFolderRelativePath = "Plainsong.settings.assetFolderRelativePath"
        static let defaultFileExtension = "Plainsong.settings.defaultFileExtension"
    }
}
