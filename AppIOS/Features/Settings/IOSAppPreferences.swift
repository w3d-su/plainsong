import EditorKitIOS
import Foundation
import SwiftUI
import WorkspaceKitIOS

@MainActor final class IOSAppPreferences: ObservableObject {
    enum Appearance: String, CaseIterable { case system, light, dark }
    enum NewFileExtension: String, CaseIterable { case md, mdx }
    private static let keyPrefix = "Plainsong.ios.settings."

    @Published var editorAppearance: Appearance
    @Published private(set) var editorFontName: String
    @Published private(set) var editorFontSize: Double
    @Published private(set) var editorPalette: IOSEditorTheme.Palette
    @Published private(set) var showsLineNumbers: Bool
    @Published private(set) var typewriterSyncEnabled: Bool
    @Published private(set) var autosaveIntervalSeconds: Double
    @Published private(set) var previewAppearance: Appearance
    @Published var allowsRemoteImages: Bool
    @Published private(set) var assetDirectoryName: String
    @Published private(set) var newFileExtension: NewFileExtension
    @Published private(set) var generation = 0
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults; let key = { Self.keyPrefix + $0 }
        let str = { defaults.string(forKey: key($0)) ?? "" }, dbl = { defaults.object(forKey: key($0)) as? Double }
        let flag = { defaults.object(forKey: key($0)) as? Bool }
        editorAppearance = Appearance(rawValue: str("editorAppearance")) ?? .system
        editorFontName = IOSEditorFont.resolved(defaults.string(forKey: key("editorFontName")) ?? IOSEditorFont.system)
        editorFontSize = min(max(dbl("editorFontSize") ?? 13, 10), 24)
        editorPalette = IOSEditorTheme.Palette(rawValue: str("editorPalette")) ?? .plainsong
        showsLineNumbers = flag("showsLineNumbers") ?? true; typewriterSyncEnabled = flag("typewriterSync") ?? true
        autosaveIntervalSeconds = min(max(dbl("autosaveIntervalSeconds") ?? 1, 0.5), 30)
        previewAppearance = Appearance(rawValue: str("previewAppearance")) ?? .system
        allowsRemoteImages = flag("allowsRemoteImages") ?? false
        assetDirectoryName = IOSAssetDirectory.normalized(defaults.string(forKey: key("assetDirectory")) ?? "assets")
        newFileExtension = NewFileExtension(rawValue: str("newFileExtension")) ?? .md
    }

    func setEditorFontName(_ val: String) {
        let res = IOSEditorFont.resolved(val); save(&editorFontName, res, "editorFontName", res)
    }

    func setEditorFontSize(_ val: Double) {
        let cl = min(max(val, 10), 24); save(&editorFontSize, cl, "editorFontSize", cl)
    }

    func setEditorPalette(_ val: IOSEditorTheme.Palette) {
        save(&editorPalette, val, "editorPalette", val.rawValue)
    }

    func setShowsLineNumbers(_ val: Bool) {
        save(&showsLineNumbers, val, "showsLineNumbers", val)
    }

    func setTypewriterSyncEnabled(_ val: Bool) {
        save(&typewriterSyncEnabled, val, "typewriterSync", val)
    }

    func setAutosaveIntervalSeconds(_ val: Double) {
        let cl = min(max(val, 0.5), 30); save(&autosaveIntervalSeconds, cl, "autosaveIntervalSeconds", cl)
    }

    func setPreviewAppearance(_ val: Appearance) {
        save(&previewAppearance, val, "previewAppearance", val.rawValue)
    }

    func setAssetDirectoryName(_ val: String) {
        let nm = IOSAssetDirectory.normalized(val); save(&assetDirectoryName, nm, "assetDirectory", nm)
    }

    func setNewFileExtension(_ val: NewFileExtension) {
        save(&newFileExtension, val, "newFileExtension", val.rawValue)
    }

    var autosaveDelayNanoseconds: UInt64 {
        UInt64((autosaveIntervalSeconds * 1_000_000_000).rounded())
    }

    func save<T: Equatable>(_ slot: inout T, _ val: T, _ suffix: String, _ raw: Any) {
        guard slot != val else { return }
        slot = val; defaults.set(raw, forKey: Self.keyPrefix + suffix); generation += 1
    }
}

extension EnvironmentValues { @Entry var plainsongPreferences: IOSAppPreferences? }

struct IOSSettingsView: View {
    @ObservedObject var preferences: IOSAppPreferences
    @Environment(\.dismiss) private var dismiss
    @State private var folderDraft = ""
    @State private var folderNote: String?
    @FocusState private var folderFocused: Bool
    @AppStorage("Plainsong.ios.settings.showsDiagnostics") private var showsDiagnostics = false
    @Environment(\.plainsongPerformanceProbe) private var probe

    var body: some View {
        let pr = preferences, info = Bundle.main.infoDictionary ?? [:]
        let sh = info["CFBundleShortVersionString"] as? String ?? "?", bd = info["CFBundleVersion"] as? String ?? "?"
        let autoB = Binding.ios({ pr.autosaveIntervalSeconds }, pr.setAutosaveIntervalSeconds)
        let prevB = Binding.ios({ pr.previewAppearance }, pr.setPreviewAppearance)
        let setRem: @MainActor (Bool) -> Void = { pr.save(&pr.allowsRemoteImages, $0, "allowsRemoteImages", $0) }
        let remB = Binding.ios({ pr.allowsRemoteImages }, setRem)
        let extB = Binding.ios({ pr.newFileExtension }, pr.setNewFileExtension)
        let commit = {
            let res = IOSAssetFolderDraft.commit(folderDraft, to: pr); folderDraft = res.name; folderNote = res.note
        }
        let saveF = "Plainsong writes the current file after you pause typing for this long."
        let prevF = "Remote images load from HTTPS. Scripts and other remote content stay blocked. " +
            "Export still omits remote images."
        let fileF = "New files use this extension.\nInserted images are copied into the image folder beside the " +
            "document.\nThe folder is one name, not a path. A hidden or invalid name uses assets."
        NavigationStack {
            Form {
                editorSection
                Section(header: Text("Saving"), footer: Text(saveF)) {
                    let sec = String(format: "%.1f seconds", pr.autosaveIntervalSeconds)
                    LabeledContent("Autosave after") {
                        Stepper(value: autoB, in: 0.5 ... 30, step: 0.5) { Text(sec).monospacedDigit() }
                            .accessibilityLabel("Autosave delay").accessibilityValue(sec)
                    }
                }
                Section(header: Text("Preview"), footer: Text(prevF)) {
                    appearancePicker(prevB, "Preview appearance"); Toggle("Allow remote images", isOn: remB)
                }
                Section(header: Text("Files"), footer: Text(fileF)) {
                    Picker("New file", selection: extB) {
                        ForEach(IOSAppPreferences.NewFileExtension.allCases, id: \.self) {
                            Text(".\($0.rawValue)").tag($0)
                        }
                    }.iosID("settings.newFileExtension")
                    TextField("Image folder", text: $folderDraft).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().submitLabel(.done).onSubmit(commit).focused($folderFocused)
                        .onChange(of: folderFocused) { _, foc in if !foc { commit() } }.iosID("settings.assetDirectory")
                    if let folderNote { Text(folderNote).iosMuted(.footnote) }
                }
                Section {
                    LabeledContent("Version", value: "\(sh) (\(bd))").contentShape(Rectangle())
                        .onTapGesture(count: 5) { showsDiagnostics.toggle() }
                    if showsDiagnostics, let probe {
                        Button("Performance Probe") { probe.isPanelPresented = true; dismiss() }
                            .iosID("settings.performanceProbe")
                    }
                }
            }.onAppear { folderDraft = pr.assetDirectoryName }.onDisappear(perform: commit)
                .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline).toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.iosID("settings.done") }
                }
        }
    }

    private func appearancePicker(_ sel: Binding<IOSAppPreferences.Appearance>, _ label: String) -> some View {
        Picker("Appearance", selection: sel) {
            ForEach(IOSAppPreferences.Appearance.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
        }.accessibilityLabel(label)
    }

    private var editorSection: some View {
        let pr = preferences, pts = Int(pr.editorFontSize)
        let sizeB = Binding.ios({ pr.editorFontSize }, pr.setEditorFontSize)
        let setApp: @MainActor (IOSAppPreferences.Appearance) -> Void = {
            pr.save(&pr.editorAppearance, $0, "editorAppearance", $0.rawValue)
        }
        let appB = Binding.ios({ pr.editorAppearance }, setApp)
        let foot = "Font, size, theme, and line numbers apply to the source editor.\nSyntax colors follow the " +
            "theme.\nTypewriter sync follows the line you are reading when the preview is visible."
        return Section(header: Text("Editor"), footer: Text(foot)) {
            appearancePicker(appB, "Editor appearance")
            Picker("Font", selection: .ios({ pr.editorFontName }, pr.setEditorFontName)) {
                ForEach(IOSEditorFont.availableTitles(), id: \.self) { Text($0).tag($0) }
            }.iosID("settings.font")
            Picker("Theme", selection: .ios({ pr.editorPalette }, pr.setEditorPalette)) {
                ForEach(IOSEditorTheme.Palette.allCases) { Text($0 == .plainsong ? "Plainsong" : "Graphite").tag($0) }
            }.iosID("settings.theme")
            LabeledContent("Font size") {
                Stepper(value: sizeB, in: 10 ... 24, step: 1) { Text("\(pts) pt").monospacedDigit() }
                    .accessibilityLabel("Editor font size").accessibilityValue("\(pts) points")
            }
            Toggle("Line numbers", isOn: .ios({ pr.showsLineNumbers }, pr.setShowsLineNumbers))
                .iosID("settings.lineNumbers")
            Toggle(isOn: .ios({ pr.typewriterSyncEnabled }, pr.setTypewriterSyncEnabled)) {
                Text("Typewriter sync"); Text("Keep the editor and preview on the same line.")
            }.iosID("settings.typewriter")
        }
    }
}

enum IOSAssetFolderDraft {
    @MainActor static func commit(_ draft: String, to prefs: IOSAppPreferences) -> (name: String, note: String?) {
        prefs.setAssetDirectoryName(draft)
        let stored = prefs.assetDirectoryName, typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed == stored ? (stored, nil)
            : (stored, typed.isEmpty ? "Images use \(stored)." : "Images use \(stored) instead.")
    }
}

struct IOSSettingsLink: View {
    @Environment(\.plainsongPreferences) private var preferences
    @State private var presented = false
    var body: some View {
        if let prefs = preferences {
            iosIconBtn("Settings", "gearshape", "settings") { presented = true }
                .sheet(isPresented: $presented) { IOSSettingsView(preferences: prefs).presentationDetents([
                    .medium,
                    .large,
                ]) }
        }
    }
}
