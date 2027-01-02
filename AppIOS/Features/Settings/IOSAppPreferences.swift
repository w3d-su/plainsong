import EditorKitIOS
import Foundation
import SwiftUI
import WorkspaceKitIOS

/// Settings that change a live iOS behavior. Experimental WYSIWYG stays off
/// this screen: the iOS editor does not implement it, and a toggle that does
/// nothing would be a false control.
@MainActor
final class IOSAppPreferences: ObservableObject {
    enum Appearance: String, CaseIterable, Identifiable {
        case system, light, dark
        var id: String {
            rawValue
        }

        var title: String {
            rawValue.capitalized
        }
    }

    enum NewFileExtension: String, CaseIterable, Identifiable {
        case md, mdx
        var id: String {
            rawValue
        }

        var title: String {
            ".\(rawValue)"
        }
    }

    static let minimumAutosaveIntervalSeconds = 0.5
    static let maximumAutosaveIntervalSeconds = 30.0
    static let minimumEditorFontSize = 10.0
    static let maximumEditorFontSize = 24.0
    private static let keyPrefix = "Plainsong.ios.settings."

    @Published private(set) var editorAppearance: Appearance
    @Published private(set) var editorFontName: String
    @Published private(set) var editorFontSize: Double
    @Published private(set) var editorPalette: IOSEditorTheme.Palette
    @Published private(set) var showsLineNumbers: Bool
    @Published private(set) var typewriterSyncEnabled: Bool
    @Published private(set) var autosaveIntervalSeconds: Double
    @Published private(set) var previewAppearance: Appearance
    @Published private(set) var allowsRemoteImages: Bool
    @Published private(set) var assetDirectoryName: String
    @Published private(set) var newFileExtension: NewFileExtension
    /// Bumped after every persisted change so SwiftUI can reapply live behavior.
    @Published private(set) var generation = 0

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let key = { Self.keyPrefix + $0 }
        editorAppearance = Appearance(rawValue: defaults.string(forKey: key("editorAppearance")) ?? "") ?? .system
        editorFontName = IOSEditorFont.resolved(defaults.string(forKey: key("editorFontName")) ?? IOSEditorFont.system)
        editorFontSize = Self.clamp(
            defaults.object(forKey: key("editorFontSize")) as? Double ?? 13,
            Self.minimumEditorFontSize ... Self.maximumEditorFontSize
        )
        editorPalette = IOSEditorTheme.Palette(rawValue: defaults.string(forKey: key("editorPalette")) ?? "")
            ?? .plainsong
        showsLineNumbers = defaults.object(forKey: key("showsLineNumbers")) as? Bool ?? true
        typewriterSyncEnabled = defaults.object(forKey: key("typewriterSync")) as? Bool ?? true
        autosaveIntervalSeconds = Self.clamp(
            defaults.object(forKey: key("autosaveIntervalSeconds")) as? Double ?? 1,
            Self.minimumAutosaveIntervalSeconds ... Self.maximumAutosaveIntervalSeconds
        )
        previewAppearance = Appearance(rawValue: defaults.string(forKey: key("previewAppearance")) ?? "") ?? .system
        allowsRemoteImages = defaults.object(forKey: key("allowsRemoteImages")) as? Bool ?? false
        assetDirectoryName = IOSAssetDirectory.normalized(defaults.string(forKey: key("assetDirectory")) ?? "assets")
        newFileExtension = NewFileExtension(rawValue: defaults.string(forKey: key("newFileExtension")) ?? "") ?? .md
    }

    func setEditorAppearance(_ value: Appearance) {
        persist(&editorAppearance, value, suffix: "editorAppearance", raw: value.rawValue)
    }

    func setEditorFontName(_ name: String) {
        let resolved = IOSEditorFont.resolved(name)
        persist(&editorFontName, resolved, suffix: "editorFontName", raw: resolved)
    }

    func setEditorFontSize(_ size: Double) {
        let clamped = Self.clamp(size, Self.minimumEditorFontSize ... Self.maximumEditorFontSize)
        persist(&editorFontSize, clamped, suffix: "editorFontSize", raw: clamped)
    }

    func setEditorPalette(_ value: IOSEditorTheme.Palette) {
        persist(&editorPalette, value, suffix: "editorPalette", raw: value.rawValue)
    }

    func setShowsLineNumbers(_ value: Bool) {
        persist(&showsLineNumbers, value, suffix: "showsLineNumbers", raw: value)
    }

    func setTypewriterSyncEnabled(_ value: Bool) {
        persist(&typewriterSyncEnabled, value, suffix: "typewriterSync", raw: value)
    }

    func setAutosaveIntervalSeconds(_ seconds: Double) {
        let clamped = Self.clamp(seconds, Self.minimumAutosaveIntervalSeconds ... Self.maximumAutosaveIntervalSeconds)
        persist(&autosaveIntervalSeconds, clamped, suffix: "autosaveIntervalSeconds", raw: clamped)
    }

    func setPreviewAppearance(_ value: Appearance) {
        persist(&previewAppearance, value, suffix: "previewAppearance", raw: value.rawValue)
    }

    func setAllowsRemoteImages(_ value: Bool) {
        persist(&allowsRemoteImages, value, suffix: "allowsRemoteImages", raw: value)
    }

    func setAssetDirectoryName(_ name: String) {
        let normalized = IOSAssetDirectory.normalized(name)
        persist(&assetDirectoryName, normalized, suffix: "assetDirectory", raw: normalized)
    }

    func setNewFileExtension(_ value: NewFileExtension) {
        persist(&newFileExtension, value, suffix: "newFileExtension", raw: value.rawValue)
    }

    var autosaveDelayNanoseconds: UInt64 {
        UInt64((autosaveIntervalSeconds * 1_000_000_000).rounded())
    }

    private func persist<T: Equatable>(_ storage: inout T, _ value: T, suffix: String, raw: Any) {
        guard storage != value else { return }
        storage = value
        defaults.set(raw, forKey: Self.keyPrefix + suffix)
        generation += 1
    }

    private static func clamp(_ value: Double, _ bounds: ClosedRange<Double>) -> Double {
        min(max(value, bounds.lowerBound), bounds.upperBound)
    }
}

private struct IOSPreferencesKey: EnvironmentKey { static let defaultValue: IOSAppPreferences? = nil }

extension EnvironmentValues {
    var plainsongPreferences: IOSAppPreferences? {
        get { self[IOSPreferencesKey.self] }
        set { self[IOSPreferencesKey.self] = newValue }
    }
}

/// Grouped settings for the behaviors iOS actually applies. The system form
/// supplies Dynamic Type, Dark Mode, and VoiceOver.
struct IOSSettingsView: View {
    @ObservedObject var preferences: IOSAppPreferences
    @Environment(\.dismiss) private var dismiss
    /// The image folder is edited as a draft and normalized once, on Return or when the
    /// field loses focus, so spaces and an emptied field can be typed.
    @State private var folderDraft = ""
    @State private var folderNote: String?
    @FocusState private var folderFieldFocused: Bool
    /// Diagnostics stay out of sight until the version row is tapped five times.
    @AppStorage(IOSDiagnosticsVisibility.key) private var showsDiagnostics = false
    @Environment(\.plainsongPerformanceProbe) private var performanceProbe

    var body: some View {
        NavigationStack {
            Form {
                editorSection
                savingSection
                previewSection
                filesSection
                diagnosticsSection
            }
            .onAppear { folderDraft = preferences.assetDirectoryName }
            .onDisappear(perform: commitFolderDraft)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("plainsong.ios.settings.done")
                }
            }
        }
    }

    private var editorSection: some View {
        Section {
            Picker("Appearance", selection: bind(\.editorAppearance, preferences.setEditorAppearance)) {
                ForEach(IOSAppPreferences.Appearance.allCases) { Text($0.title).tag($0) }
            }
            .accessibilityLabel("Editor appearance")
            Picker("Font", selection: bind(\.editorFontName, preferences.setEditorFontName)) {
                ForEach(IOSEditorFont.availableTitles(), id: \.self) { Text($0).tag($0) }
            }
            .accessibilityIdentifier("plainsong.ios.settings.font")
            Picker("Theme", selection: bind(\.editorPalette, preferences.setEditorPalette)) {
                ForEach(IOSEditorTheme.Palette.allCases) { Text($0.settingsTitle).tag($0) }
            }
            .accessibilityIdentifier("plainsong.ios.settings.theme")
            LabeledContent("Font size") {
                Stepper(
                    value: bind(\.editorFontSize, preferences.setEditorFontSize),
                    in: IOSAppPreferences.minimumEditorFontSize ... IOSAppPreferences.maximumEditorFontSize,
                    step: 1
                ) { Text("\(Int(preferences.editorFontSize)) pt").monospacedDigit() }
                    .accessibilityLabel("Editor font size")
                    .accessibilityValue("\(Int(preferences.editorFontSize)) points")
            }
            Toggle("Line numbers", isOn: bind(\.showsLineNumbers, preferences.setShowsLineNumbers))
                .accessibilityIdentifier("plainsong.ios.settings.lineNumbers")
            Toggle(isOn: bind(\.typewriterSyncEnabled, preferences.setTypewriterSyncEnabled)) {
                Text("Typewriter sync")
                Text("Keep the editor and preview on the same line.")
            }
            .accessibilityIdentifier("plainsong.ios.settings.typewriter")
        } header: { Text("Editor") } footer: {
            Text("Font, size, theme, and line numbers apply to the source editor.")
            Text("Syntax colors follow the theme.")
            Text("Typewriter sync follows the line you are reading when the preview is visible.")
        }
    }

    private var savingSection: some View {
        let range = IOSAppPreferences.minimumAutosaveIntervalSeconds ... IOSAppPreferences
            .maximumAutosaveIntervalSeconds
        return Section {
            LabeledContent("Autosave after") {
                Stepper(
                    value: bind(\.autosaveIntervalSeconds, preferences.setAutosaveIntervalSeconds),
                    in: range,
                    step: 0.5
                ) { Text("\(preferences.autosaveIntervalSeconds, specifier: "%.1f") seconds").monospacedDigit() }
                    .accessibilityLabel("Autosave delay")
                    .accessibilityValue("\(preferences.autosaveIntervalSeconds, specifier: "%.1f") seconds")
            }
        } header: { Text("Saving") } footer: {
            Text("Plainsong writes the current file after you pause typing for this long.")
        }
    }

    private var previewSection: some View {
        Section {
            Picker("Appearance", selection: bind(\.previewAppearance, preferences.setPreviewAppearance)) {
                ForEach(IOSAppPreferences.Appearance.allCases) { Text($0.title).tag($0) }
            }
            .accessibilityLabel("Preview appearance")
            Toggle("Allow remote images", isOn: bind(\.allowsRemoteImages, preferences.setAllowsRemoteImages))
        } header: { Text("Preview") } footer: {
            Text(
                "Remote images load from HTTPS. Scripts and other remote content stay blocked. " +
                    "Export still omits remote images."
            )
        }
    }

    private var filesSection: some View {
        Section {
            Picker("New file", selection: bind(\.newFileExtension, preferences.setNewFileExtension)) {
                ForEach(IOSAppPreferences.NewFileExtension.allCases) { Text($0.title).tag($0) }
            }
            .accessibilityIdentifier("plainsong.ios.settings.newFileExtension")
            TextField("Image folder", text: $folderDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit(commitFolderDraft)
                .focused($folderFieldFocused)
                .onChange(of: folderFieldFocused) { _, focused in if !focused { commitFolderDraft() } }
                .accessibilityIdentifier("plainsong.ios.settings.assetDirectory")
            if let folderNote { Text(folderNote).font(.footnote).foregroundStyle(.secondary) }
        } header: { Text("Files") } footer: {
            Text("New files use this extension.")
            Text("Inserted images are copied into the image folder beside the document.")
            Text("The folder is one name, not a path. A hidden or invalid name uses assets.")
        }
    }

    private var diagnosticsSection: some View {
        Section {
            LabeledContent("Version", value: IOSDiagnosticsVisibility.versionText)
                .contentShape(Rectangle())
                .onTapGesture(count: 5) { showsDiagnostics.toggle() }
            if showsDiagnostics, let performanceProbe {
                Button("Performance Probe") {
                    performanceProbe.isPanelPresented = true
                    dismiss()
                }
                .accessibilityIdentifier("plainsong.ios.settings.performanceProbe")
            }
        }
    }

    private func bind<T>(
        _ keyPath: KeyPath<IOSAppPreferences, T>, _ set: @escaping @MainActor (T) -> Void
    ) -> Binding<T> {
        Binding(get: { preferences[keyPath: keyPath] }, set: set)
    }

    func commitFolderDraft() {
        let result = IOSAssetFolderDraft.commit(folderDraft, to: preferences)
        folderDraft = result.name
        folderNote = result.note
    }
}

enum IOSDiagnosticsVisibility {
    static let key = "Plainsong.ios.settings.showsDiagnostics"
    static var versionText: String {
        let info = Bundle.main.infoDictionary ?? [:]
        return "\(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
    }
}

enum IOSAssetFolderDraft {
    /// Saves the draft and reports when the stored name differs from what was typed.
    @MainActor
    static func commit(_ draft: String, to preferences: IOSAppPreferences) -> (name: String, note: String?) {
        preferences.setAssetDirectoryName(draft)
        let stored = preferences.assetDirectoryName
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard typed != stored else { return (stored, nil) }
        return (stored, typed.isEmpty ? "Images use \(stored)." : "Images use \(stored) instead.")
    }
}

struct IOSSettingsLink: View {
    @Environment(\.plainsongPreferences) private var preferences
    @State private var presented = false

    var body: some View {
        if let preferences {
            Button { presented = true } label: { Label("Settings", systemImage: "gearshape") }
                .accessibilityIdentifier("plainsong.ios.settings")
                .sheet(isPresented: $presented) {
                    IOSSettingsView(preferences: preferences).presentationDetents([.medium, .large])
                }
        }
    }
}

extension IOSEditorTheme.Palette {
    var settingsTitle: String {
        switch self {
        case .plainsong: "Plainsong"
        case .graphite: "Graphite"
        }
    }
}
