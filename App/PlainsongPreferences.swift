import AppKit
import Combine
import EditorKit
import Foundation
import MarkdownCore
import PreviewKit
import WorkspaceKit

struct EditorThemeChoice: Identifiable, Equatable {
    var id: String
    var name: String
}

@MainActor
final class PlainsongPreferences: ObservableObject {
    enum PreviewTheme: String, CaseIterable, Identifiable {
        case system, light, dark
        var id: String {
            rawValue
        }

        var displayName: String {
            switch self {
            case .system: "Automatic"
            case .light: "Light"
            case .dark: "Dark"
            }
        }
    }

    enum DefaultFileExtension: String, CaseIterable, Identifiable {
        case md, mdx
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

    @Published var defaultFolderURL: URL?
    @Published var autosaveIntervalSeconds: Double
    @Published var appAppearance: AppAppearance
    @Published var editorFontName: String
    @Published var editorFontSize: Double
    @Published var showsLineNumbers: Bool
    @Published var typewriterSyncEnabled: Bool
    @Published var editorTheme: MarkdownEditorTheme
    @Published var editorThemeIdentifier: String
    @Published var importedEditorThemes: [CustomThemeDocument]
    @Published var resolvedEditorSyntaxTheme: MarkdownSyntaxTheme
    @Published var editorThemeFallbackNotice: String?
    /// Reduce Motion, Reduce Transparency and Increase Contrast, which change how the
    /// selected theme's backdrop is drawn (`themeBackdrop`).
    @Published var themeAccessibility: EditorThemeAccessibility
    @Published var previewTheme: PreviewTheme
    @Published var allowsRemoteImages: Bool
    /// How the preview, HTML and PDF export, and Print show a single line break inside a
    /// paragraph (project-reference.md §11). Never changes the source or the editor.
    @Published var previewLineBreaks: PreviewLineBreaks
    @Published var experimentalWYSIWYGEnabled: Bool
    @Published var assetFolderRelativePath: String
    @Published var defaultFileExtension: DefaultFileExtension

    var onChange: (() -> Void)?
    var confirmEditorThemeReplacement: (String, String) -> Bool
    var revealEditorThemeFile: (URL) -> Void
    let userDefaults: UserDefaults
    let editorThemeLibrary: EditorThemeLibrary
    var editorThemeRevision = 0
    var editorThemeContrastObservation: EditorThemeContrastObservation?

    init(userDefaults: UserDefaults = .standard, editorThemeLibrary: EditorThemeLibrary = .production()) {
        self.userDefaults = userDefaults
        self.editorThemeLibrary = editorThemeLibrary
        confirmEditorThemeReplacement = { CustomThemeReplacePrompt.confirm(identifier: $0, name: $1) }
        revealEditorThemeFile = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        defaultFolderURL = Self.resolveDefaultFolderURL(from: userDefaults)
        autosaveIntervalSeconds = Self.clamped(
            userDefaults.object(forKey: Keys.autosaveIntervalSeconds) as? Double ?? Self.defaultAutosaveIntervalSeconds,
            in: Self.minimumAutosaveIntervalSeconds ... Self.maximumAutosaveIntervalSeconds
        )
        appAppearance = userDefaults.string(forKey: Keys.appAppearance).flatMap(AppAppearance.init) ?? .system
        editorFontName = userDefaults.string(forKey: Keys.editorFontName)
            ?? MarkdownSyntaxHighlighter.systemMonospacedFontName
        editorFontSize = Self.clamped(
            userDefaults.object(forKey: Keys.editorFontSize) as? Double
                ?? Double(MarkdownSyntaxHighlighter.defaultFont.pointSize),
            in: Self.minimumEditorFontSize ... Self.maximumEditorFontSize
        )
        showsLineNumbers = userDefaults.object(forKey: Keys.showsLineNumbers) as? Bool ?? true
        typewriterSyncEnabled = userDefaults.object(forKey: Keys.typewriterSyncEnabled) as? Bool ?? true
        let stored = StoredEditorTheme.load(
            library: editorThemeLibrary, identifier: userDefaults.string(forKey: Keys.editorTheme)
        )
        importedEditorThemes = stored.themes
        editorThemeIdentifier = stored.identifier
        editorTheme = stored.theme
        resolvedEditorSyntaxTheme = stored.syntaxTheme
        editorThemeFallbackNotice = stored.notice
        themeAccessibility = EditorThemeAccessibility.current
        previewTheme = userDefaults.string(forKey: Keys.previewTheme).flatMap(PreviewTheme.init) ?? .system
        allowsRemoteImages = userDefaults.object(forKey: Keys.allowsRemoteImages) as? Bool ?? false
        previewLineBreaks = userDefaults.string(forKey: Keys.previewLineBreaks)
            .flatMap(PreviewLineBreaks.init) ?? .standard
        experimentalWYSIWYGEnabled = userDefaults.object(forKey: Keys.experimentalWYSIWYGEnabled) as? Bool ?? false
        assetFolderRelativePath = Self.normalizedAssetFolder(
            userDefaults.string(forKey: Keys.assetFolderRelativePath) ?? Self.defaultAssetFolderRelativePath
        )
        defaultFileExtension = userDefaults.string(forKey: Keys.defaultFileExtension)
            .flatMap(DefaultFileExtension.init) ?? .md
        observeEditorThemeAccessibilityChanges()
    }

    var editorFont: NSFont {
        MarkdownSyntaxHighlighter.editorFont(named: editorFontName, size: CGFloat(editorFontSize))
    }

    var editorAppearanceID: String {
        "\(editorThemeIdentifier)#\(editorThemeRevision):\(editorFontName):\(editorFontSize)"
    }

    /// What the window draws behind the editor and the preview (project-reference.md §11). Only a
    /// built-in theme has a backdrop; imported themes are colors only.
    var themeBackdrop: EditorThemeBackdrop {
        MarkdownEditorTheme(rawValue: editorThemeIdentifier)?.backdrop(for: themeAccessibility) ?? .none
    }

    /// The theme the live preview renders with. While a glass theme draws its backdrop the
    /// preview page is that theme, transparent over the same glass and following the
    /// window's appearance; otherwise it is the Preview setting. Export reads `previewTheme`,
    /// so a saved or printed page never depends on the editor theme.
    var livePreviewTheme: String {
        guard themeBackdrop != .none, let theme = MarkdownEditorTheme(rawValue: editorThemeIdentifier) else {
            return previewTheme.rawValue
        }
        return theme.rawValue
    }

    var canManageSelectedEditorThemeFile: Bool {
        MarkdownEditorTheme(rawValue: editorThemeIdentifier) == nil
            && editorThemeLibrary.existingFileURL(identifier: editorThemeIdentifier) != nil
    }

    /// The imported document for the selected id, or nil for a built-in or a file that
    /// failed validation. Highlighting reads this instead of `NSColor`, which is not Sendable.
    var selectedCustomEditorTheme: CustomThemeDocument? {
        guard MarkdownEditorTheme(rawValue: editorThemeIdentifier) == nil else { return nil }
        return importedEditorThemes.first { $0.id == editorThemeIdentifier }
    }

    var editorThemePickerChoices: [EditorThemeChoice] {
        var choices = MarkdownEditorTheme.allCases.map { EditorThemeChoice(id: $0.rawValue, name: $0.displayName) }
        let imported = importedEditorThemes.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        let nameCounts = imported.reduce(into: [String: Int]()) { $0[themeNameKey($1.name), default: 0] += 1 }
        let builtInNames = Set(MarkdownEditorTheme.allCases.map { themeNameKey($0.displayName) })
        choices += imported.map { theme in
            let key = themeNameKey(theme.name)
            let label = builtInNames.contains(key) || nameCounts[key, default: 0] > 1
                ? "\(theme.name) (\(theme.id))" : theme.name
            return EditorThemeChoice(id: theme.id, name: label)
        }
        if !choices.contains(where: { $0.id == editorThemeIdentifier }) {
            choices.append(EditorThemeChoice(id: editorThemeIdentifier, name: "\(editorThemeIdentifier) (unavailable)"))
        }
        return choices
    }

    var editorThemePickerSections: (builtIn: [EditorThemeChoice], imported: [EditorThemeChoice]) {
        let choices = editorThemePickerChoices
        return (
            choices.filter { MarkdownEditorTheme(rawValue: $0.id) != nil },
            choices.filter { MarkdownEditorTheme(rawValue: $0.id) == nil }
        )
    }
}

@MainActor
extension PlainsongPreferences {
    func setDefaultFolderURL(_ url: URL?) throws {
        guard let url else {
            userDefaults.removeObject(forKey: Keys.defaultFolderBookmarkData)
            defaultFolderURL = nil
            notifyDidChange()
            return
        }
        let standardized = url.standardizedFileURL
        let bookmark = try SecurityScopedAccess.withAccess(to: standardized) {
            try standardized.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        }
        userDefaults.set(bookmark, forKey: Keys.defaultFolderBookmarkData)
        defaultFolderURL = standardized
        notifyDidChange()
    }

    func setAutosaveIntervalSeconds(_ seconds: Double) {
        update(
            \.autosaveIntervalSeconds,
            to: Self.clamped(seconds, in: Self.minimumAutosaveIntervalSeconds ... Self.maximumAutosaveIntervalSeconds),
            key: Keys.autosaveIntervalSeconds
        )
    }

    func setAppAppearance(_ appearance: AppAppearance) {
        updateRaw(\.appAppearance, to: appearance, key: Keys.appAppearance)
    }

    func setEditorFontName(_ fontName: String) {
        let trimmed = fontName.trimmingCharacters(in: .whitespacesAndNewlines)
        update(
            \.editorFontName,
            to: trimmed.isEmpty ? MarkdownSyntaxHighlighter.systemMonospacedFontName : trimmed,
            key: Keys.editorFontName
        )
    }

    func setEditorFontSize(_ size: Double) {
        update(
            \.editorFontSize,
            to: Self.clamped(size, in: Self.minimumEditorFontSize ... Self.maximumEditorFontSize),
            key: Keys.editorFontSize
        )
    }

    func setShowsLineNumbers(_ value: Bool) {
        update(\.showsLineNumbers, to: value, key: Keys.showsLineNumbers)
    }

    func setTypewriterSyncEnabled(_ value: Bool) {
        update(
            \.typewriterSyncEnabled,
            to: value,
            key: Keys.typewriterSyncEnabled
        )
    }

    func setPreviewTheme(_ value: PreviewTheme) {
        updateRaw(\.previewTheme, to: value, key: Keys.previewTheme)
    }

    func setAllowsRemoteImages(_ value: Bool) {
        update(\.allowsRemoteImages, to: value, key: Keys.allowsRemoteImages)
    }

    func setPreviewLineBreaks(_ value: PreviewLineBreaks) {
        updateRaw(\.previewLineBreaks, to: value, key: Keys.previewLineBreaks)
    }

    func setExperimentalWYSIWYGEnabled(_ value: Bool) {
        update(\.experimentalWYSIWYGEnabled, to: value, key: Keys.experimentalWYSIWYGEnabled)
    }

    func setAssetFolderRelativePath(_ path: String) {
        update(\.assetFolderRelativePath, to: Self.normalizedAssetFolder(path), key: Keys.assetFolderRelativePath)
    }

    func setDefaultFileExtension(_ value: DefaultFileExtension) {
        updateRaw(\.defaultFileExtension, to: value, key: Keys.defaultFileExtension)
    }

    func applyEditorThemeSelection(
        identifier: String, theme: MarkdownEditorTheme, syntaxTheme: MarkdownSyntaxTheme, notice: String?
    ) {
        editorTheme = theme
        editorThemeIdentifier = identifier
        resolvedEditorSyntaxTheme = syntaxTheme
        editorThemeFallbackNotice = notice
        editorThemeRevision &+= 1
        userDefaults.set(identifier, forKey: Keys.editorTheme)
        notifyDidChange()
    }

    func notifyDidChange() {
        onChange?()
    }

    private func update<Value: Equatable>(
        _ keyPath: ReferenceWritableKeyPath<PlainsongPreferences, Value>, to value: Value, key: String
    ) {
        guard self[keyPath: keyPath] != value else { return }
        self[keyPath: keyPath] = value
        userDefaults.set(value, forKey: key)
        notifyDidChange()
    }

    private func updateRaw<Value: RawRepresentable & Equatable>(
        _ keyPath: ReferenceWritableKeyPath<PlainsongPreferences, Value>, to value: Value, key: String
    ) {
        guard self[keyPath: keyPath] != value else { return }
        self[keyPath: keyPath] = value
        userDefaults.set(value.rawValue, forKey: key)
        notifyDidChange()
    }

    private static func clamped(_ value: Double, in range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }

    private static func normalizedAssetFolder(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultAssetFolderRelativePath : trimmed
    }

    private static func resolveDefaultFolderURL(from userDefaults: UserDefaults) -> URL? {
        guard let data = userDefaults.data(forKey: Keys.defaultFolderBookmarkData) else { return nil }
        var isStale = false
        guard let resolved = try? URL(
            resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale
        ) else { return nil }
        if isStale, let refreshed = try? SecurityScopedAccess.withAccess(to: resolved, {
            try resolved.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        }) { userDefaults.set(refreshed, forKey: Keys.defaultFolderBookmarkData) }
        return resolved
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
        static let experimentalWYSIWYGEnabled = "Plainsong.settings.experimentalWYSIWYGEnabled"
        static let assetFolderRelativePath = "Plainsong.settings.assetFolderRelativePath"
        static let defaultFileExtension = "Plainsong.settings.defaultFileExtension"
    }
}
