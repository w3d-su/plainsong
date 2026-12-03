import AppKit
import Combine
import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
final class PlainsongPreferences: ObservableObject {
    enum AppTheme: String, CaseIterable, Identifiable {
        case plainsong
        case asciiFrost = "ascii-frost"

        var id: String {
            rawValue
        }

        var displayName: String {
            switch self {
            case .plainsong:
                "Plainsong"
            case .asciiFrost:
                "ASCII Frost"
            }
        }

        var summary: String {
            switch self {
            case .plainsong:
                "Native, quiet, and familiar."
            case .asciiFrost:
                "Frozen glass with a living glyph field."
            }
        }

        var editorTheme: MarkdownEditorTheme {
            switch self {
            case .plainsong:
                .standard
            case .asciiFrost:
                .asciiFrost
            }
        }

        var previewTheme: PreviewTheme {
            switch self {
            case .plainsong:
                .system
            case .asciiFrost:
                .asciiFrost
            }
        }
    }

    enum PreviewTheme: String, CaseIterable, Identifiable {
        case system
        case light
        case dark
        case asciiFrost = "ascii-frost"

        var id: String {
            rawValue
        }

        var displayName: String {
            switch self {
            case .system:
                "System"
            case .light:
                "Light"
            case .dark:
                "Dark"
            case .asciiFrost:
                "ASCII Frost"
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
    @Published private(set) var editorFontName: String
    @Published private(set) var editorFontSize: Double
    @Published private(set) var showsLineNumbers: Bool
    @Published private(set) var typewriterSyncEnabled: Bool
    @Published private(set) var editorTheme: MarkdownEditorTheme
    @Published private(set) var editorThemeIdentifier: String
    @Published private(set) var importedEditorThemes: [CustomThemeDocument]
    @Published private(set) var resolvedEditorSyntaxTheme: MarkdownSyntaxTheme
    @Published private(set) var editorThemeFallbackNotice: String?
    @Published private(set) var previewTheme: PreviewTheme
    @Published private(set) var appTheme: AppTheme
    @Published private(set) var animatesThemeBackground: Bool
    @Published private(set) var allowsRemoteImages: Bool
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
        previewTheme = userDefaults.string(forKey: Keys.previewTheme)
            .flatMap(PreviewTheme.init(rawValue:)) ?? .system
        appTheme = userDefaults.string(forKey: Keys.appTheme)
            .flatMap(AppTheme.init(rawValue:)) ?? .plainsong
        animatesThemeBackground =
            userDefaults.object(forKey: Keys.animatesThemeBackground) as? Bool ?? true
        allowsRemoteImages = userDefaults.object(forKey: Keys.allowsRemoteImages) as? Bool ?? false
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

    var showsASCIIFrostTheme: Bool {
        appTheme == .asciiFrost
    }

    /// The preview stylesheet uses a still variant when the user turns animation off or
    /// when a native-only veto (Low Power, inactive app, hidden window) applies. The
    /// Reduce Motion, Reduce Transparency, and Increase Contrast media queries remain
    /// stylesheet-level so the live preview keeps the ordinary theme identifier for them.
    func previewThemeIdentifier(pausesMotion: Bool = false) -> String {
        if previewTheme == .asciiFrost, !animatesThemeBackground || pausesMotion {
            return "ascii-frost-still"
        }
        return previewTheme.rawValue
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

    func setPreviewTheme(_ theme: PreviewTheme) {
        guard previewTheme != theme else { return }

        previewTheme = theme
        userDefaults.set(theme.rawValue, forKey: Keys.previewTheme)
        notifyDidChange()
    }

    /// App themes are presets: choosing one applies its matching editor palette and
    /// preview appearance. The dedicated Editor and Preview pickers remain a supported
    /// way to override those two surfaces afterwards without changing the scene theme.
    func setAppTheme(_ theme: AppTheme) {
        guard appTheme != theme
            || editorThemeIdentifier != theme.editorTheme.rawValue
            || previewTheme != theme.previewTheme
        else {
            return
        }

        appTheme = theme
        userDefaults.set(theme.rawValue, forKey: Keys.appTheme)

        editorTheme = theme.editorTheme
        editorThemeIdentifier = theme.editorTheme.rawValue
        resolvedEditorSyntaxTheme = .builtIn(theme.editorTheme)
        editorThemeFallbackNotice = nil
        editorThemeRevision &+= 1
        userDefaults.set(theme.editorTheme.rawValue, forKey: Keys.editorTheme)

        previewTheme = theme.previewTheme
        userDefaults.set(theme.previewTheme.rawValue, forKey: Keys.previewTheme)
        notifyDidChange()
    }

    func setAnimatesThemeBackground(_ isEnabled: Bool) {
        guard animatesThemeBackground != isEnabled else { return }

        animatesThemeBackground = isEnabled
        userDefaults.set(isEnabled, forKey: Keys.animatesThemeBackground)
        notifyDidChange()
    }

    func setAllowsRemoteImages(_ allowsRemoteImages: Bool) {
        guard self.allowsRemoteImages != allowsRemoteImages else { return }

        self.allowsRemoteImages = allowsRemoteImages
        userDefaults.set(allowsRemoteImages, forKey: Keys.allowsRemoteImages)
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
        static let editorFontName = "Plainsong.settings.editorFontName"
        static let editorFontSize = "Plainsong.settings.editorFontSize"
        static let showsLineNumbers = "Plainsong.settings.showsLineNumbers"
        static let typewriterSyncEnabled = "Plainsong.settings.typewriterSyncEnabled"
        static let editorTheme = "Plainsong.settings.editorTheme"
        static let previewTheme = "Plainsong.settings.previewTheme"
        static let appTheme = "Plainsong.settings.appTheme"
        static let animatesThemeBackground = "Plainsong.settings.animatesThemeBackground"
        static let allowsRemoteImages = "Plainsong.settings.allowsRemoteImages"
        static let experimentalWYSIWYGEnabled = "Plainsong.settings.experimentalWYSIWYGEnabled"
        static let assetFolderRelativePath = "Plainsong.settings.assetFolderRelativePath"
        static let defaultFileExtension = "Plainsong.settings.defaultFileExtension"
    }
}
