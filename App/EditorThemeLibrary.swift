import AppKit
import Combine
import Darwin
import EditorKit
import Foundation
import MarkdownCore

/// The appearance Plainsong asks AppKit for: the macOS setting, or always light or dark.
///
/// It is applied app-wide through `NSApp.appearance`, so windows, Settings, the editor's
/// dynamic colors, and the preview's `prefers-color-scheme` all follow it (project-reference.md §11).
enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String {
        rawValue
    }

    var displayName: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// Nil leaves AppKit on the macOS appearance.
    var appearanceName: NSAppearance.Name? {
        switch self {
        case .system: nil
        case .light: .aqua
        case .dark: .darkAqua
        }
    }
}

/// Keeps `NSApp.appearance` equal to the `appAppearance` preference.
@MainActor
final class AppAppearanceController {
    static let shared = AppAppearanceController()
    private let applyAppearance: @MainActor (NSAppearance?) -> Void
    private weak var preferences: PlainsongPreferences?
    private var subscription: AnyCancellable?

    init(applyAppearance: @escaping @MainActor (NSAppearance?) -> Void = { NSApp?.appearance = $0 }) {
        self.applyAppearance = applyAppearance
    }

    /// Applies the current value at once and every later change.
    func bind(to preferences: PlainsongPreferences) {
        self.preferences = preferences
        subscription = preferences.$appAppearance.removeDuplicates().sink { [weak self] in self?.apply($0) }
    }

    /// The scene's `init` can bind before AppKit creates `NSApp`; launch applies again.
    func applyCurrentAppearance() {
        if let preferences { apply(preferences.appAppearance) }
    }

    private func apply(_ appearance: AppAppearance) {
        applyAppearance(appearance.appearanceName.flatMap(NSAppearance.init(named:)))
    }
}

@MainActor
enum CustomThemeReplacePrompt {
    static func alert(identifier: String, name: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Replace theme \"\(name)\"?"
        alert.informativeText = "A theme with the id \"\(identifier)\" is already imported. Replacing it overwrites " +
            "Plainsong's copy. The file you selected is not changed."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Replace")
        alert.addButton(withTitle: "Cancel")
        return alert
    }

    static func confirm(identifier: String, name: String) -> Bool {
        alert(identifier: identifier, name: name).runModal() == .alertFirstButtonReturn
    }
}

struct StoredEditorTheme {
    var themes: [CustomThemeDocument]
    var identifier: String
    var theme: MarkdownEditorTheme
    var syntaxTheme: MarkdownSyntaxTheme
    var notice: String?

    @MainActor
    static func load(library: EditorThemeLibrary, identifier storedIdentifier: String?) -> StoredEditorTheme {
        let catalog = library.loadCatalog()
        let themes = catalog.themes.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let identifier = storedIdentifier ?? MarkdownEditorTheme.standard.rawValue
        if let builtIn = MarkdownEditorTheme(rawValue: identifier) {
            let notice = catalog.invalidIdentifiers.contains(identifier)
                ? PlainsongPreferences.shadowedEditorThemeNotice(for: builtIn) : nil
            return StoredEditorTheme(
                themes: themes, identifier: identifier, theme: builtIn,
                syntaxTheme: .builtIn(builtIn), notice: notice
            )
        }
        if let custom = catalog.theme(identifier: identifier) {
            return StoredEditorTheme(
                themes: themes, identifier: identifier, theme: .standard, syntaxTheme: .resolving(custom), notice: nil
            )
        }
        return StoredEditorTheme(
            themes: themes, identifier: identifier, theme: .standard, syntaxTheme: .standard,
            notice: PlainsongPreferences.editorThemeFallbackNotice(for: identifier)
        )
    }
}

/// Removes the Increase Contrast observer when preferences are released.
/// `isolated deinit` needs Swift 6.2; CI still compiles this target with Xcode 16.4.
final class EditorThemeContrastObservation: @unchecked Sendable {
    private let notificationCenter: NotificationCenter
    private let observer: NSObjectProtocol

    @MainActor
    init(onChange: @escaping @MainActor @Sendable () -> Void) {
        MarkdownSyntaxTheme
            .noteAccessibilityIncreaseContrast(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
        notificationCenter = NSWorkspace.shared.notificationCenter
        observer = notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                MarkdownSyntaxTheme.noteAccessibilityIncreaseContrast(
                    NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
                )
                onChange()
            }
        }
    }

    deinit { notificationCenter.removeObserver(observer) }
}

struct EditorThemeCatalog: Equatable {
    var themes: [CustomThemeDocument]
    var invalidIdentifiers: Set<String>
    func theme(identifier: String) -> CustomThemeDocument? {
        themes.first { $0.id == identifier }
    }
}

enum EditorThemeStoreError: Equatable, Error, LocalizedError {
    case unreadable, failedToStore
    case invalid(CustomThemeValidationFailure)
    case notFound(String)

    var errorDescription: String? {
        switch self {
        case .unreadable: "The theme file could not be read."
        case let .invalid(failure): EditorThemeValidationMessage.text(for: failure)
        case let .notFound(identifier): "No imported theme with the id \"\(identifier)\" was found."
        case .failedToStore: "The theme could not be saved."
        }
    }
}

enum EditorThemeImportResult: Equatable {
    case imported(CustomThemeDocument)
    case replacementDeclined(id: String)
}

enum EditorThemeValidationMessage {
    // swiftlint:disable:next cyclomatic_complexity
    static func text(for failure: CustomThemeValidationFailure) -> String {
        switch failure {
        case .exceedsMaximumSize: "Theme files must be 64 KiB or smaller."
        case .invalidUTF8: "Theme files must be UTF-8 text."
        case .invalidJSON: "The theme file is not a JSON object of schema version 1."
        case let .unknownField(field):
            "The theme file has an unknown field \"\(field)\". Schema version 1 rejects the whole file."
        case let .missingField(field): "The theme file is missing \"\(field)\"."
        case let .unsupportedSchemaVersion(version):
            "Theme schema version \(version) is not supported. This version of Plainsong reads version 1."
        case .identifier: "Theme ids must be 1-64 characters from a-z, 0-9, and hyphen."
        case let .reservedIdentifier(identifier): "\"\(identifier)\" is a built-in theme id."
        case .name:
            "Theme names must include visible text and be 1-128 Unicode scalars after trimming, with no control, " +
                "format, or line-break characters, and cannot start with a combining mark."
        case let .color(field): "\"\(field)\" must be a #RRGGBB or #RRGGBBAA color."
        case let .nonOpaqueColor(field):
            "\"\(field)\" must be opaque. text, caret, and background accept #RRGGBB or #RRGGBBAA with alpha FF."
        }
    }
}

struct EditorThemeLibrary {
    let directory: URL
    private let fileManager: FileManager

    init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
    }

    static func production(fileManager: FileManager = .default) -> EditorThemeLibrary {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let directory = support
            .appendingPathComponent("Plainsong", isDirectory: true)
            .appendingPathComponent("Themes", isDirectory: true)
        return EditorThemeLibrary(directory: directory, fileManager: fileManager)
    }

    func loadCatalog() -> EditorThemeCatalog {
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return EditorThemeCatalog(themes: [], invalidIdentifiers: []) }
        var themes: [CustomThemeDocument] = []
        var invalid: Set<String> = []
        for url in files where url.pathExtension == "json" {
            let identifier = url.deletingPathExtension().lastPathComponent
            guard let data = try? readThemeFile(at: url),
                  case let .success(document) = CustomThemeValidation.validate(data),
                  document.id == identifier
            else {
                invalid.insert(identifier)
                continue
            }
            themes.append(document)
        }
        return EditorThemeCatalog(themes: themes, invalidIdentifiers: invalid)
    }

    func importTheme(data: Data, replacingExisting: (CustomThemeDocument) -> Bool) throws -> EditorThemeImportResult {
        let document: CustomThemeDocument
        switch CustomThemeValidation.validate(data) {
        case let .success(validated): document = validated
        case let .failure(failure): throw EditorThemeStoreError.invalid(failure)
        }
        guard let destination = themeFileURL(identifier: document.id) else {
            throw EditorThemeStoreError.invalid(.identifier)
        }
        if fileManager.fileExists(atPath: destination.path), !replacingExisting(document) {
            return .replacementDeclined(id: document.id)
        }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: destination, options: .atomic)
        } catch { throw EditorThemeStoreError.failedToStore }
        return .imported(document)
    }

    /// Reads at most 64 KiB + 1 byte. `O_NOFOLLOW` rejects a symlink, and `O_NONBLOCK`
    /// keeps a FIFO from stalling the main actor. The open descriptor is checked with
    /// `fstat`, so a file replaced after the path lookup is not trusted from `resourceValues`.
    func readThemeFile(at url: URL) throws -> Data {
        let maximum = CustomThemeDocument.maximumByteCount
        let descriptor = url.withUnsafeFileSystemRepresentation { rep -> Int32 in
            guard let rep else { return -1 }
            return Darwin.open(rep, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw EditorThemeStoreError.unreadable }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0 else {
            throw EditorThemeStoreError.unreadable
        }
        let byteCount = Int(clamping: info.st_size)
        if byteCount > maximum { throw EditorThemeStoreError.invalid(.exceedsMaximumSize(byteCount: byteCount)) }
        var data = Data()
        let cap = maximum + 1
        do {
            while data.count < cap, let chunk = try handle.read(upToCount: cap - data.count), !chunk.isEmpty {
                data.append(chunk)
            }
        } catch { throw EditorThemeStoreError.unreadable }
        if data.count > maximum { throw EditorThemeStoreError.invalid(.exceedsMaximumSize(byteCount: data.count)) }
        return data
    }

    func existingFileURL(identifier: String) -> URL? {
        guard let url = themeFileURL(identifier: identifier),
              fileManager.fileExists(atPath: url.path) else { return nil }
        return url
    }

    @discardableResult
    func moveToTrash(identifier: String) throws -> URL {
        guard let url = existingFileURL(identifier: identifier) else {
            throw EditorThemeStoreError.notFound(identifier)
        }
        var trashed: NSURL?
        do { try fileManager.trashItem(at: url, resultingItemURL: &trashed) } catch {
            throw EditorThemeStoreError.failedToStore
        }
        guard let trashed else { throw EditorThemeStoreError.failedToStore }
        return trashed as URL
    }

    private func themeFileURL(identifier: String) -> URL? {
        guard CustomThemeValidation.isIdentifier(identifier), !identifier.contains("/") else { return nil }
        let url = directory.appendingPathComponent("\(identifier).json", isDirectory: false)
        guard url.standardizedFileURL.deletingLastPathComponent().path == directory.standardizedFileURL.path else {
            return nil
        }
        return url
    }
}

@MainActor
extension PlainsongPreferences {
    func setEditorTheme(_ theme: MarkdownEditorTheme) {
        guard editorTheme != theme || editorThemeIdentifier != theme.rawValue else { return }
        applyEditorThemeSelection(identifier: theme.rawValue, theme: theme, syntaxTheme: .builtIn(theme), notice: nil)
    }

    func selectEditorTheme(identifier: String) {
        if let builtIn = MarkdownEditorTheme(rawValue: identifier) {
            setEditorTheme(builtIn)
            return
        }
        guard editorThemeIdentifier != identifier,
              let document = importedEditorThemes.first(where: { $0.id == identifier })
        else { return }
        applyEditorThemeSelection(
            identifier: identifier, theme: .standard, syntaxTheme: .resolving(document), notice: nil
        )
    }

    @discardableResult
    func importEditorTheme(from url: URL) throws -> EditorThemeImportResult {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let data = try editorThemeLibrary.readThemeFile(at: url)
        let result = try editorThemeLibrary.importTheme(data: data) { confirmEditorThemeReplacement($0.id, $0.name) }
        if case let .imported(document) = result {
            reloadImportedEditorThemes()
            applyEditorThemeSelection(
                identifier: document.id, theme: .standard, syntaxTheme: .resolving(document), notice: nil
            )
        }
        return result
    }

    func revealSelectedEditorTheme() {
        guard let url = editorThemeLibrary.existingFileURL(identifier: editorThemeIdentifier) else { return }
        revealEditorThemeFile(url)
    }

    @discardableResult
    func removeSelectedEditorTheme() throws -> URL {
        let trashed = try editorThemeLibrary.moveToTrash(identifier: editorThemeIdentifier)
        reloadImportedEditorThemes()
        setEditorTheme(.standard)
        return trashed
    }

    func dismissEditorThemeFallbackNotice() {
        guard editorThemeFallbackNotice != nil else { return }
        editorThemeFallbackNotice = nil
        notifyDidChange()
    }

    func reloadImportedEditorThemes() {
        importedEditorThemes = editorThemeLibrary.loadCatalog().themes.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    func observeEditorThemeAccessibilityChanges() {
        guard editorThemeContrastObservation == nil else { return }
        editorThemeContrastObservation = EditorThemeContrastObservation { [weak self] in
            self?.reapplyEditorThemeForAccessibilityChange()
        }
    }

    /// Increase Contrast changes which built-in color a custom slot must inherit. Re-resolve
    /// so the open editor's chrome picks up the built-in colors. Highlight colors follow the
    /// same setting when AppKit resolves them; that path does not rebuild the theme per key.
    ///
    /// The glass themes fall back to the standard colors the same way, and the accommodations
    /// also decide their backdrop (`themeBackdrop`), so they are recorded first.
    func reapplyEditorThemeForAccessibilityChange(_ accessibility: EditorThemeAccessibility = .current) {
        let contrastChanged = accessibility.increaseContrast != themeAccessibility.increaseContrast
        // The colors read this flag when AppKit resolves them, so it must agree with the backdrop.
        MarkdownSyntaxTheme.noteAccessibilityIncreaseContrast(accessibility.increaseContrast)
        if themeAccessibility != accessibility {
            themeAccessibility = accessibility
            notifyDidChange()
        }
        if let document = selectedCustomEditorTheme {
            applyEditorThemeSelection(
                identifier: editorThemeIdentifier, theme: .standard,
                syntaxTheme: .resolving(document), notice: editorThemeFallbackNotice
            )
        } else if contrastChanged,
                  let theme = MarkdownEditorTheme(rawValue: editorThemeIdentifier), theme.glass != nil
        {
            applyEditorThemeSelection(
                identifier: editorThemeIdentifier, theme: theme,
                syntaxTheme: .builtIn(theme), notice: editorThemeFallbackNotice
            )
        }
    }

    static func editorThemeFallbackNotice(for identifier: String) -> String {
        "The editor theme \"\(identifier)\" could not be read. Plainsong is using the built-in " +
            "theme for this launch, and the saved selection was kept."
    }

    static func shadowedEditorThemeNotice(for theme: MarkdownEditorTheme) -> String {
        "\"\(theme.rawValue)\" is now the id of the built-in theme \(theme.displayName), so the " +
            "theme imported under that id was not loaded. Import it again with another id to use it."
    }

    func themeNameKey(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}
