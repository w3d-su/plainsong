import AppKit
import EditorKit
import PreviewKit
import SwiftUI
import UniformTypeIdentifiers

private typealias Prefs = PlainsongPreferences

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    var updateSettings: UpdateSettingsModel?
    var body: some View {
        SettingsTabs(preferences: appState.preferences, updateSettings: updateSettings).frame(width: 500)
    }
}

private struct SettingsTabs: View {
    @ObservedObject var preferences: Prefs
    var updateSettings: UpdateSettingsModel?
    @State private var folderIcon: NSImage?
    private static let fonts = [
        MarkdownSyntaxHighlighter.systemMonospacedFontName, "SF Mono", "Menlo", "Monaco", "Courier New",
    ]
    private static let wysiwygNote = "Off by default and incomplete. Folds inline Markdown (headings, emphasis, "
        + "inline code) as you type. Once enabled, cycle into it from the View menu (⌘⇧P); it falls back to "
        + "source-only if the editor mechanism is unavailable. "
        + "Source-only and source + preview remain the default modes."
    private static let lineBreakNote = "How the preview, exported HTML and PDF, and printing show a single line "
        + "break inside a paragraph. Standard Markdown shows it as a space. Your files are not changed."

    var body: some View {
        let pref = preferences, hasUpd = updateSettings != nil, choices = pref.editorThemePickerSections
        let autoRange = Prefs.minimumAutosaveIntervalSeconds ... Prefs.maximumAutosaveIntervalSeconds
        let sizeRange = Prefs.minimumEditorFontSize ... Prefs.maximumEditorFontSize
        let choose = {
            if let url = pickPanel(dirs: true, dir: pref.defaultFolderURL, prompt: "Choose") {
                try? pref.setDefaultFolderURL(url)
            }
        }
        let runTheme: (String, () throws -> Void) -> Void = { msg, work in
            do { try work() } catch { EditorThemeFailureAlert.make(messageText: msg, error: error).runModal() }
        }
        TabView {
            Form {
                sec("Light and Dark override macOS in every Plainsong window.") {
                    menuPicker("Appearance",
                               AppAppearance.allCases, pref.bind(\.appAppearance, pref.setAppAppearance), \.displayName)
                }
                sec("Open and Save panels start in this folder.") {
                    LabeledContent("Default folder") {
                        HStack(spacing: 8) {
                            if let url = pref.defaultFolderURL {
                                Label { Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle) } icon: {
                                    if let ic = folderIcon {
                                        Image(nsImage: ic).resizable().frame(width: 16, height: 16)
                                    } else { Image(systemName: "folder") }
                                }.help(url.path(percentEncoded: false))
                            } else { Text("None").foregroundStyle(.secondary) }
                            Menu {
                                Button("Choose…", action: choose)
                                Button("Clear") { try? pref.setDefaultFolderURL(nil) }
                                    .disabled(pref.defaultFolderURL == nil)
                            } label: { Text(pref.defaultFolderURL == nil ? "Choose…" : "Change") }
                                primaryAction: { choose() }.fixedSize()
                        }
                    }
                }
                sec("Plainsong saves automatically once you pause typing for this long.") {
                    LabeledContent("Autosave after") {
                        let autoB = pref.bind(\.autosaveIntervalSeconds, pref.setAutosaveIntervalSeconds)
                        HStack(spacing: 4) {
                            Text("\(pref.autosaveIntervalSeconds, specifier: "%.1f") seconds").monospacedDigit()
                            Stepper("Autosave after", value: autoB, in: autoRange, step: 0.5).labelsHidden()
                        }
                    }
                }
                if let updateSettings { UpdateSettingsSection(model: updateSettings) }
            }.formStyle(.grouped).frame(minHeight: hasUpd ? 420 : nil, alignment: .top)
                .frame(height: hasUpd ? nil : 304).fixedSize(horizontal: false, vertical: hasUpd)
                .onChange(of: pref.defaultFolderURL, initial: true) { _, url in
                    folderIcon = url.map { NSWorkspace.shared.icon(forFile: $0.path(percentEncoded: false)) }
                }.tabItem { Label("General", systemImage: "gearshape") }
            Form {
                Section {
                    menuPicker("Font", Self.fonts, pref.bind(\.editorFontName, pref.setEditorFontName), \.self)
                    LabeledContent("Size") {
                        let szB = pref.bind(\.editorFontSize, pref.setEditorFontSize)
                        HStack(spacing: 4) {
                            Text("\(Int(pref.editorFontSize)) pt").monospacedDigit()
                            Stepper("Size", value: szB, in: sizeRange, step: 1).labelsHidden()
                        }
                    }
                    let thmB = pref.bind(\.editorThemeIdentifier) { pref.selectEditorTheme(identifier: $0) }
                    Picker("Theme", selection: thmB) {
                        Section("Built-in") { ForEach(choices.builtIn) { Text($0.name).tag($0.id) } }
                        if !choices.imported
                            .isEmpty { Section("Imported") { ForEach(choices.imported) { Text($0.name).tag($0.id) } } }
                    }
                    HStack {
                        Button("Import Theme…") {
                            guard let url = pickPanel(dirs: false, types: [.json], prompt: "Import") else { return }
                            runTheme("Could not import theme") { _ = try pref.importEditorTheme(from: url) }
                        }
                        Button("Reveal in Finder") { pref.revealSelectedEditorTheme() }
                            .disabled(!pref.canManageSelectedEditorThemeFile)
                        Button("Remove") {
                            runTheme("Could not remove theme") { _ = try pref.removeSelectedEditorTheme() }
                        }.disabled(!pref.canManageSelectedEditorThemeFile)
                    }
                    Toggle("Show line numbers", isOn: pref.bind(\.showsLineNumbers, pref.setShowsLineNumbers))
                }
                Section {
                    Toggle(isOn: pref.bind(\.typewriterSyncEnabled, pref.setTypewriterSyncEnabled)) {
                        Text("Typewriter sync"); Text("Keep the editor and preview scrolled to the same place.")
                    }
                }
                sec(Self.wysiwygNote) {
                    Toggle(isOn: pref.bind(\.experimentalWYSIWYGEnabled, pref.setExperimentalWYSIWYGEnabled)) {
                        Text("WYSIWYG mode"); Text("Experimental")
                    }
                }
            }.formStyle(.grouped).frame(height: 468).tabItem { Label("Editor", systemImage: "character.cursor.ibeam") }
            Form {
                sec("Automatic follows the appearance chosen in General.") {
                    menuPicker("Appearance",
                               Prefs.PreviewTheme.allCases, pref.bind(\.previewTheme, pref.setPreviewTheme),
                               \.displayName)
                }
                sec("Loads images from HTTPS addresses. Scripts and other remote content stay blocked.") {
                    Toggle("Allow remote images", isOn: pref.bind(\.allowsRemoteImages, pref.setAllowsRemoteImages))
                }
                sec(Self.lineBreakNote) {
                    menuPicker("Line breaks",
                               PreviewLineBreaks.allCases, pref.bind(\.previewLineBreaks, pref.setPreviewLineBreaks),
                               \.displayName)
                }
            }.formStyle(.grouped).frame(height: 330).tabItem { Label("Preview", systemImage: "eye") }
            Form {
                sec("Pasted and dropped images are copied into this folder, relative to the document.") {
                    TextField("Image folder",
                              text: pref.bind(\.assetFolderRelativePath, pref.setAssetFolderRelativePath))
                        .multilineTextAlignment(
                            .trailing
                        )
                }
                Section {
                    let extB = pref.bind(\.defaultFileExtension, pref.setDefaultFileExtension)
                    menuPicker("Default extension", Prefs.DefaultFileExtension.allCases, extB, \.displayName)
                }
            }.formStyle(.grouped).frame(height: 220).tabItem { Label("Files", systemImage: "folder") }
        }
    }

    private func menuPicker<T: Hashable>(_ title: String, _ items: [T], _ sel: Binding<T>,
                                         _ kp: KeyPath<T, String>) -> some View
    {
        Picker(title, selection: sel) { ForEach(items, id: \.self) { Text($0[keyPath: kp]).tag($0) } }
    }

    private func sec(_ note: String, @ViewBuilder _ body: () -> some View) -> some View {
        Section(content: body, footer: {
            Text(note).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        })
    }

    private func pickPanel(dirs: Bool, types: [UTType] = [], dir: URL? = nil, prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = dirs; panel.canChooseFiles = !dirs; panel.allowsMultipleSelection = false
        if !types.isEmpty { panel.allowedContentTypes = types }; panel.directoryURL = dir; panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url : nil
    }
}

private struct UpdateSettingsSection: View {
    @ObservedObject var model: UpdateSettingsModel
    var body: some View {
        let chk = model.bind(\.automaticallyChecksForUpdates, model.setAutomaticallyChecksForUpdates)
        let dl = model.bind(\.automaticallyDownloadsUpdates, model.setAutomaticallyDownloadsUpdates)
        Section {
            Toggle("Automatically check for updates", isOn: chk)
            Toggle("Automatically download and install updates", isOn: dl)
                .disabled(!model.automaticallyChecksForUpdates)
            Toggle("Receive beta updates", isOn: model.bind(\.receivesBetaUpdates, model.setReceivesBetaUpdates))
        } footer: {
            Text("Beta updates include prereleases. Automatic download stays off until you turn it on.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

@MainActor enum EditorThemeFailureAlert {
    static func make(messageText: String, error: Error) -> NSAlert {
        let alert = NSAlert(); alert.messageText = messageText; alert.informativeText = error
            .localizedDescription; return alert
    }
}
