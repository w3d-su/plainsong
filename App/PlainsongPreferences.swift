import AppKit
import Combine
import EditorKit
import Foundation
import MarkdownCore
import PreviewKit
import WorkspaceKit

struct EditorThemeChoice: Identifiable, Equatable { var id: String, name: String }

@MainActor final class PlainsongPreferences: ObservableObject {
    enum PreviewTheme: String, CaseIterable, RawStringIdentifiable {
        case system, light, dark
        var displayName: String {
            self == .system ? "Automatic" : self == .light ? "Light" : "Dark"
        }
    }

    enum DefaultFileExtension: String, CaseIterable, RawStringIdentifiable {
        case md, mdx
        var displayName: String {
            ".\(rawValue)"
        }
    }

    static let defaultAutosaveIntervalSeconds = 1.0, defaultAssetFolderRelativePath = "assets"
    static let minimumAutosaveIntervalSeconds = 0.5, maximumAutosaveIntervalSeconds = 30.0
    static let minimumEditorFontSize = 10.0, maximumEditorFontSize = 24.0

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
    @Published var themeAccessibility: EditorThemeAccessibility
    @Published var previewTheme: PreviewTheme
    @Published var allowsRemoteImages: Bool
    @Published var previewLineBreaks: PreviewLineBreaks
    @Published var experimentalWYSIWYGEnabled: Bool
    @Published var assetFolderRelativePath: String
    @Published var defaultFileExtension: DefaultFileExtension

    var onChange: (() -> Void)?, confirmEditorThemeReplacement: (String, String) -> Bool
    var revealEditorThemeFile: (URL) -> Void, editorThemeRevision = 0
    let userDefaults: UserDefaults, editorThemeLibrary: EditorThemeLibrary
    var editorThemeContrastObservation: EditorThemeContrastObservation?

    init(userDefaults ud: UserDefaults = .standard, editorThemeLibrary: EditorThemeLibrary = .production()) {
        userDefaults = ud; self.editorThemeLibrary = editorThemeLibrary
        confirmEditorThemeReplacement = { CustomThemeReplacePrompt.confirm(identifier: $0, name: $1) }
        revealEditorThemeFile = { revealInFinder($0) }
        let defB: (String, Bool) -> Bool = { ud.object(forKey: $0) as? Bool ?? $1 }
        let defD: (String, Double) -> Double = { ud.object(forKey: $0) as? Double ?? $1 }
        func raw<T: RawRepresentable>(_ key: String, _ fb: T) -> T where T.RawValue == String {
            ud.string(forKey: key).flatMap(T.init) ?? fb
        }
        defaultFolderURL = Self.resolveDefaultFolder(from: ud)
        let sec = defD(Keys.autosaveIntervalSeconds, Self.defaultAutosaveIntervalSeconds)
        autosaveIntervalSeconds = min(max(sec, Self.minimumAutosaveIntervalSeconds),
                                      Self.maximumAutosaveIntervalSeconds)
        appAppearance = raw(Keys.appAppearance, .system)
        editorFontName = ud.string(forKey: Keys.editorFontName) ?? MarkdownSyntaxHighlighter.systemMonospacedFontName
        let fsz = defD(Keys.editorFontSize, Double(MarkdownSyntaxHighlighter.defaultFont.pointSize))
        editorFontSize = min(max(fsz, Self.minimumEditorFontSize), Self.maximumEditorFontSize)
        showsLineNumbers = defB(Keys.showsLineNumbers, true)
        typewriterSyncEnabled = defB(Keys.typewriterSyncEnabled, true)
        let cat = editorThemeLibrary.loadCatalog(); importedEditorThemes = Self.sortedThemes(cat.themes)
        let id = ud.string(forKey: Keys.editorTheme) ?? MarkdownEditorTheme.standard.rawValue
        editorThemeIdentifier = id
        if let builtIn = MarkdownEditorTheme(rawValue: id) {
            editorTheme = builtIn; resolvedEditorSyntaxTheme = .builtIn(builtIn)
            editorThemeFallbackNotice = cat.invalidIdentifiers.contains(id) ? Self
                .shadowedEditorThemeNotice(for: builtIn) : nil
        } else if let custom = cat.themes.first(where: { $0.id == id }) {
            editorTheme = .standard; resolvedEditorSyntaxTheme = .resolving(custom); editorThemeFallbackNotice = nil
        } else {
            editorTheme = .standard; resolvedEditorSyntaxTheme = .standard
            editorThemeFallbackNotice = Self.editorThemeFallbackNotice(for: id)
        }
        themeAccessibility = .current; previewTheme = raw(Keys.previewTheme, .system)
        allowsRemoteImages = defB(Keys.allowsRemoteImages, false)
        previewLineBreaks = raw(Keys.previewLineBreaks, .standard)
        experimentalWYSIWYGEnabled = defB(Keys.experimentalWYSIWYGEnabled, false)
        let folder = (ud.string(forKey: Keys.assetFolderRelativePath) ?? Self.defaultAssetFolderRelativePath)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        assetFolderRelativePath = folder.isEmpty ? Self.defaultAssetFolderRelativePath : folder
        defaultFileExtension = raw(Keys.defaultFileExtension, .md)
        editorThemeContrastObservation = EditorThemeContrastObservation { [weak self] in
            self?.reapplyEditorThemeForAccessibilityChange()
        }
    }

    var editorFont: NSFont {
        MarkdownSyntaxHighlighter.editorFont(named: editorFontName, size: CGFloat(editorFontSize))
    }

    var editorAppearanceID: String {
        "\(editorThemeIdentifier)#\(editorThemeRevision):\(editorFontName):\(editorFontSize)"
    }

    var themeBackdrop: EditorThemeBackdrop {
        MarkdownEditorTheme(rawValue: editorThemeIdentifier)?.backdrop(for: themeAccessibility) ?? .none
    }

    var livePreviewTheme: String {
        themeBackdrop != .none
            ? (MarkdownEditorTheme(rawValue: editorThemeIdentifier)?.rawValue ?? previewTheme.rawValue)
            : previewTheme.rawValue
    }

    var canManageSelectedEditorThemeFile: Bool {
        MarkdownEditorTheme(rawValue: editorThemeIdentifier) == nil
            && editorThemeLibrary.existingFileURL(identifier: editorThemeIdentifier) != nil
    }

    var selectedCustomEditorTheme: CustomThemeDocument? {
        MarkdownEditorTheme(rawValue: editorThemeIdentifier) == nil
            ? importedEditorThemes.first { $0.id == editorThemeIdentifier } : nil
    }

    var editorThemePickerChoices: [EditorThemeChoice] {
        let keyOf: (String) -> String = {
            $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        }
        var choices = MarkdownEditorTheme.allCases.map { EditorThemeChoice(id: $0.rawValue, name: $0.displayName) }
        let imported = Self.sortedThemes(importedEditorThemes)
        let counts = imported.reduce(into: [String: Int]()) { $0[keyOf($1.name), default: 0] += 1 }
        let builtIns = Set(MarkdownEditorTheme.allCases.map { keyOf($0.displayName) })
        choices += imported.map { theme in
            let key = keyOf(theme.name), dup = builtIns.contains(key) || counts[key, default: 0] > 1
            return EditorThemeChoice(id: theme.id, name: dup ? "\(theme.name) (\(theme.id))" : theme.name)
        }
        if !choices.contains(where: { $0.id == editorThemeIdentifier }) {
            choices.append(EditorThemeChoice(id: editorThemeIdentifier, name: "\(editorThemeIdentifier) (unavailable)"))
        }
        return choices
    }

    var editorThemePickerSections: (builtIn: [EditorThemeChoice], imported: [EditorThemeChoice]) {
        let all = editorThemePickerChoices
        return (all.filter { MarkdownEditorTheme(rawValue: $0.id) != nil },
                all.filter { MarkdownEditorTheme(rawValue: $0.id) == nil })
    }

    func setDefaultFolderURL(_ url: URL?) throws {
        guard let url else {
            userDefaults
                .removeObject(forKey: Keys.defaultFolderBookmarkData); defaultFolderURL = nil; onChange?(); return
        }
        let std = url.standardizedFileURL
        let data = try SecurityScopedAccess.withAccess(to: std) {
            try std.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        userDefaults.set(data, forKey: Keys.defaultFolderBookmarkData); defaultFolderURL = std; onChange?()
    }

    func setAutosaveIntervalSeconds(_ sec: Double) {
        let clamped = min(max(sec, Self.minimumAutosaveIntervalSeconds), Self.maximumAutosaveIntervalSeconds)
        store(\.autosaveIntervalSeconds, clamped, Keys.autosaveIntervalSeconds)
    }

    func setAppAppearance(_ val: AppAppearance) {
        store(\.appAppearance, val, Keys.appAppearance, stored: val.rawValue)
    }

    func setEditorFontName(_ fontName: String) {
        let tr = fontName.trimmingCharacters(in: .whitespacesAndNewlines)
        let val = tr.isEmpty ? MarkdownSyntaxHighlighter.systemMonospacedFontName : tr
        store(\.editorFontName, val, Keys.editorFontName)
    }

    func setEditorFontSize(_ size: Double) {
        let val = min(max(size, Self.minimumEditorFontSize), Self.maximumEditorFontSize)
        store(\.editorFontSize, val, Keys.editorFontSize)
    }

    func setShowsLineNumbers(_ val: Bool) {
        store(\.showsLineNumbers, val, Keys.showsLineNumbers)
    }

    func setTypewriterSyncEnabled(_ val: Bool) {
        store(\.typewriterSyncEnabled, val, Keys.typewriterSyncEnabled)
    }

    func setPreviewTheme(_ val: PreviewTheme) {
        store(\.previewTheme, val, Keys.previewTheme, stored: val.rawValue)
    }

    func setAllowsRemoteImages(_ val: Bool) {
        store(\.allowsRemoteImages, val, Keys.allowsRemoteImages)
    }

    func setPreviewLineBreaks(_ val: PreviewLineBreaks) {
        store(\.previewLineBreaks, val, Keys.previewLineBreaks, stored: val.rawValue)
    }

    func setExperimentalWYSIWYGEnabled(_ val: Bool) {
        store(\.experimentalWYSIWYGEnabled, val, Keys.experimentalWYSIWYGEnabled)
    }

    func setAssetFolderRelativePath(_ path: String) {
        let tr = path.trimmingCharacters(in: .whitespacesAndNewlines)
        store(\.assetFolderRelativePath,
              tr.isEmpty ? Self.defaultAssetFolderRelativePath : tr, Keys.assetFolderRelativePath)
    }

    func setDefaultFileExtension(_ val: DefaultFileExtension) {
        store(\.defaultFileExtension, val, Keys.defaultFileExtension, stored: val.rawValue)
    }

    func applyEditorThemeSelection(
        identifier: String, theme: MarkdownEditorTheme, syntaxTheme: MarkdownSyntaxTheme, notice: String?
    ) {
        editorTheme = theme; editorThemeIdentifier = identifier; resolvedEditorSyntaxTheme = syntaxTheme
        editorThemeFallbackNotice = notice; editorThemeRevision &+= 1
        userDefaults.set(identifier, forKey: Keys.editorTheme); onChange?()
    }

    private func store<V: Equatable>(
        _ kp: ReferenceWritableKeyPath<PlainsongPreferences, V>, _ value: V, _ key: String, stored: Any? = nil
    ) {
        guard self[keyPath: kp] != value else { return }
        self[keyPath: kp] = value; userDefaults.set(stored ?? value, forKey: key); onChange?()
    }

    private static func resolveDefaultFolder(from ud: UserDefaults) -> URL? {
        guard let data = ud.data(forKey: Keys.defaultFolderBookmarkData) else { return nil }; var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &isStale
        ) else { return nil }
        if isStale, let refreshed = try? SecurityScopedAccess.withAccess(to: url, {
            try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        }) { ud.set(refreshed, forKey: Keys.defaultFolderBookmarkData) }
        return url
    }

    enum Keys {
        private static let pfx = "Plainsong.settings."
        static let defaultFolderBookmarkData = "\(pfx)defaultFolderBookmark", appAppearance = "\(pfx)appAppearance"
        static let autosaveIntervalSeconds = "\(pfx)autosaveIntervalSeconds", editorFontName = "\(pfx)editorFontName"
        static let editorFontSize = "\(pfx)editorFontSize", showsLineNumbers = "\(pfx)showsLineNumbers"
        static let typewriterSyncEnabled = "\(pfx)typewriterSyncEnabled", editorTheme = "\(pfx)editorTheme"
        static let previewTheme = "\(pfx)previewTheme", allowsRemoteImages = "\(pfx)allowsRemoteImages"
        static let previewLineBreaks = "\(pfx)previewLineBreaks", defaultFileExtension = "\(pfx)defaultFileExtension"
        static let experimentalWYSIWYGEnabled = "\(pfx)experimentalWYSIWYGEnabled"
        static let assetFolderRelativePath = "\(pfx)assetFolderRelativePath"
    }
}
