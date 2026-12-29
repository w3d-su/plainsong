import AppKit
import Combine
import Darwin
import EditorKit
import Foundation
import MarkdownCore

protocol RawStringIdentifiable: RawRepresentable, Identifiable where RawValue == String {}
extension RawStringIdentifiable { var id: String {
    rawValue
} }

enum AppAppearance: String, CaseIterable, RawStringIdentifiable {
    case system, light, dark
    var displayName: String {
        self == .system ? "System" : self == .light ? "Light" : "Dark"
    }

    var appearanceName: NSAppearance.Name? {
        self == .system ? nil : self == .light ? .aqua : .darkAqua
    }
}

@MainActor final class AppAppearanceController {
    static let shared = AppAppearanceController()
    private let applyAppearance: @MainActor (NSAppearance?) -> Void
    private weak var preferences: PlainsongPreferences?
    private var sub: AnyCancellable?

    init(applyAppearance: @escaping @MainActor (NSAppearance?) -> Void = { NSApp?.appearance = $0 }) {
        self.applyAppearance = applyAppearance
    }

    func bind(to prefs: PlainsongPreferences) {
        preferences = prefs
        sub = prefs.$appAppearance.removeDuplicates().sink { [weak self] in
            self?.applyAppearance($0.appearanceName.flatMap(NSAppearance.init(named:)))
        }
    }

    func applyCurrentAppearance() {
        if let pref = preferences {
            applyAppearance(pref.appAppearance.appearanceName.flatMap(NSAppearance.init(named:)))
        }
    }
}

@MainActor enum CustomThemeReplacePrompt {
    static func alert(identifier: String, name: String) -> NSAlert {
        let alert = NSAlert(); alert.messageText = "Replace theme \"\(name)\"?"
        alert.informativeText = "A theme with the id \"\(identifier)\" is already imported. Replacing it overwrites "
            + "Plainsong's copy. The file you selected is not changed."
        alert.alertStyle = .warning; alert.addButton(withTitle: "Replace"); alert.addButton(withTitle: "Cancel")
        return alert
    }

    static func confirm(identifier: String, name: String) -> Bool {
        alert(identifier: identifier, name: name).runModal() == .alertFirstButtonReturn
    }
}

final class EditorThemeContrastObservation: @unchecked Sendable {
    private let nc = NSWorkspace.shared.notificationCenter, observer: NSObjectProtocol

    @MainActor init(onChange: @escaping @MainActor @Sendable () -> Void) {
        let sync: @MainActor () -> Void = {
            MarkdownSyntaxTheme
                .noteAccessibilityIncreaseContrast(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
        }
        sync()
        observer = nc.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { _ in Task { @MainActor in sync(); onChange() } }
    }

    deinit { nc.removeObserver(observer) }
}

enum EditorThemeStoreError: Equatable, Error, LocalizedError {
    case unreadable, failedToStore, invalid(CustomThemeValidationFailure), notFound(String)

    var errorDescription: String? {
        switch self {
        case .unreadable: "The theme file could not be read."
        case let .notFound(id): "No imported theme with the id \"\(id)\" was found."
        case .failedToStore: "The theme could not be saved."
        case let .invalid(failure):
            switch failure {
            case .exceedsMaximumSize: "Theme files must be 64 KiB or smaller."
            case .invalidUTF8: "Theme files must be UTF-8 text."
            case .invalidJSON: "The theme file is not a JSON object of schema version 1."
            case let .unknownField(field):
                "The theme file has an unknown field \"\(field)\". Schema version 1 rejects the whole file."
            case let .missingField(field): "The theme file is missing \"\(field)\"."
            case let .unsupportedSchemaVersion(ver):
                "Theme schema version \(ver) is not supported. This version of Plainsong reads version 1."
            case .identifier: "Theme ids must be 1-64 characters from a-z, 0-9, and hyphen."
            case let .reservedIdentifier(id): "\"\(id)\" is a built-in theme id."
            case .name:
                "Theme names must include visible text and be 1-128 Unicode scalars after trimming, "
                    + "with no control, format, or line-break characters, and cannot start with a combining mark."
            case let .color(field): "\"\(field)\" must be a #RRGGBB or #RRGGBBAA color."
            case let .nonOpaqueColor(field):
                "\"\(field)\" must be opaque. text, caret, and background accept #RRGGBB or #RRGGBBAA with alpha FF."
            }
        }
    }
}

enum EditorThemeImportResult: Equatable { case imported(CustomThemeDocument), replacementDeclined(id: String) }

struct EditorThemeLibrary {
    let directory: URL
    var fileManager: FileManager = .default

    static func production(fileManager: FileManager = .default) -> EditorThemeLibrary {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return Self(directory: support.appendingPathComponent("Plainsong/Themes", isDirectory: true),
                    fileManager: fileManager)
    }

    func loadCatalog() -> (themes: [CustomThemeDocument], invalidIdentifiers: Set<String>) {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return ([], []) }
        var themes: [CustomThemeDocument] = [], invalid: Set<String> = []
        for url in files where url.pathExtension == "json" {
            let id = url.deletingPathExtension().lastPathComponent
            guard let data = try? readThemeFile(at: url), case let .success(doc) = CustomThemeValidation.validate(data),
                  doc.id == id else { invalid.insert(id); continue }
            themes.append(doc)
        }
        return (themes, invalid)
    }

    func importTheme(data: Data, replacingExisting: (CustomThemeDocument) -> Bool) throws -> EditorThemeImportResult {
        let doc = try CustomThemeValidation.validate(data).mapError(EditorThemeStoreError.invalid).get()
        guard let dest = themeURL(doc.id) else { throw EditorThemeStoreError.invalid(.identifier) }
        if fileManager.fileExists(atPath: dest.path),
           !replacingExisting(doc) { return .replacementDeclined(id: doc.id) }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: dest, options: .atomic)
        } catch { throw EditorThemeStoreError.failedToStore }
        return .imported(doc)
    }

    func readThemeFile(at url: URL) throws -> Data {
        let maxB = Int64(CustomThemeDocument.maximumByteCount)
        do {
            return try readRegularFileNoFollow(at: url,
                                               flags: O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, maxBytes: maxB)
        } catch let NoFollowReadError.tooLarge(sz) {
            throw EditorThemeStoreError.invalid(.exceedsMaximumSize(byteCount: Int(clamping: sz)))
        } catch { throw EditorThemeStoreError.unreadable }
    }

    func existingFileURL(identifier: String) -> URL? {
        guard let url = themeURL(identifier), fileManager.fileExists(atPath: url.path) else { return nil }; return url
    }

    @discardableResult func moveToTrash(identifier: String) throws -> URL {
        guard let url = existingFileURL(identifier: identifier)
        else { throw EditorThemeStoreError.notFound(identifier) }
        var trashed: NSURL?
        do { try fileManager.trashItem(at: url, resultingItemURL: &trashed) } catch {
            throw EditorThemeStoreError.failedToStore
        }
        guard let trashed else { throw EditorThemeStoreError.failedToStore }; return trashed as URL
    }

    private func themeURL(_ id: String) -> URL? {
        guard CustomThemeValidation.isIdentifier(id), !id.contains("/") else { return nil }
        let url = directory.appendingPathComponent("\(id).json", isDirectory: false)
        return url.standardizedFileURL.deletingLastPathComponent().path == directory.standardizedFileURL
            .path ? url : nil
    }
}

@MainActor extension PlainsongPreferences {
    func setEditorTheme(_ theme: MarkdownEditorTheme) {
        guard editorTheme != theme || editorThemeIdentifier != theme.rawValue else { return }
        applyEditorThemeSelection(identifier: theme.rawValue, theme: theme, syntaxTheme: .builtIn(theme), notice: nil)
    }

    func selectEditorTheme(identifier: String) {
        if let builtIn = MarkdownEditorTheme(rawValue: identifier) { setEditorTheme(builtIn); return }
        guard editorThemeIdentifier != identifier, let doc = importedEditorThemes.first(where: { $0.id == identifier })
        else { return }
        applyEditorThemeSelection(identifier: identifier, theme: .standard, syntaxTheme: .resolving(doc), notice: nil)
    }

    @discardableResult func importEditorTheme(from url: URL) throws -> EditorThemeImportResult {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let data = try editorThemeLibrary.readThemeFile(at: url)
        let res = try editorThemeLibrary.importTheme(data: data) { confirmEditorThemeReplacement($0.id, $0.name) }
        if case let .imported(doc) = res {
            importedEditorThemes = Self.sortedThemes(editorThemeLibrary.loadCatalog().themes)
            applyEditorThemeSelection(identifier: doc.id, theme: .standard, syntaxTheme: .resolving(doc), notice: nil)
        }
        return res
    }

    func revealSelectedEditorTheme() {
        if let url = editorThemeLibrary
            .existingFileURL(identifier: editorThemeIdentifier) { revealEditorThemeFile(url) }
    }

    @discardableResult func removeSelectedEditorTheme() throws -> URL {
        let trashed = try editorThemeLibrary.moveToTrash(identifier: editorThemeIdentifier)
        importedEditorThemes = Self.sortedThemes(editorThemeLibrary.loadCatalog().themes)
        setEditorTheme(.standard); return trashed
    }

    func dismissEditorThemeFallbackNotice() {
        guard editorThemeFallbackNotice != nil else { return }; editorThemeFallbackNotice = nil; onChange?()
    }

    func reapplyEditorThemeForAccessibilityChange(_ accessibility: EditorThemeAccessibility = .current) {
        let contrastChanged = accessibility.increaseContrast != themeAccessibility.increaseContrast
        MarkdownSyntaxTheme.noteAccessibilityIncreaseContrast(accessibility.increaseContrast)
        if themeAccessibility != accessibility { themeAccessibility = accessibility; onChange?() }
        let id = editorThemeIdentifier, note = editorThemeFallbackNotice
        if let doc = selectedCustomEditorTheme {
            applyEditorThemeSelection(identifier: id, theme: .standard, syntaxTheme: .resolving(doc), notice: note)
        } else if contrastChanged, let theme = MarkdownEditorTheme(rawValue: id), theme.glass != nil {
            applyEditorThemeSelection(identifier: id, theme: theme, syntaxTheme: .builtIn(theme), notice: note)
        }
    }

    static func sortedThemes(_ themes: [CustomThemeDocument]) -> [CustomThemeDocument] {
        themes.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func editorThemeFallbackNotice(for identifier: String) -> String {
        "The editor theme \"\(identifier)\" could not be read. Plainsong is using the built-in "
            + "theme for this launch, and the saved selection was kept."
    }

    static func shadowedEditorThemeNotice(for theme: MarkdownEditorTheme) -> String {
        "\"\(theme.rawValue)\" is now the id of the built-in theme \(theme.displayName), so the "
            + "theme imported under that id was not loaded. Import it again with another id to use it."
    }
}
