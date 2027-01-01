import AppKit
import EditorKit
import PreviewKit
import SwiftUI
import UniformTypeIdentifiers

/// Settings window in the System Settings idiom: one tab per area, grouped forms, and
/// footers that explain what a control changes instead of separate help text.
struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    var updateSettings: UpdateSettingsModel?

    var body: some View {
        TabView {
            GeneralSettingsPane(preferences: appState.preferences, updateSettings: updateSettings)
                .tabItem { Label("General", systemImage: "gearshape") }
            EditorSettingsPane(preferences: appState.preferences)
                .tabItem { Label("Editor", systemImage: "character.cursor.ibeam") }
            PreviewSettingsPane(preferences: appState.preferences)
                .tabItem { Label("Preview", systemImage: "eye") }
            FilesSettingsPane(preferences: appState.preferences)
                .tabItem { Label("Files", systemImage: "folder") }
        }
        .frame(width: 500)
    }
}

private struct GeneralSettingsPane: View {
    @ObservedObject var preferences: PlainsongPreferences
    var updateSettings: UpdateSettingsModel?
    @State private var defaultFolderIcon: NSImage?

    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: Binding(
                    get: { preferences.appAppearance },
                    set: { preferences.setAppAppearance($0) }
                )) {
                    ForEach(AppAppearance.allCases) { Text($0.displayName).tag($0) }
                }
            } footer: { SettingsFooter("Light and Dark override macOS in every Plainsong window.") }

            Section {
                LabeledContent("Default folder") {
                    HStack(spacing: 8) {
                        if let folderURL = preferences.defaultFolderURL {
                            Label {
                                Text(folderURL.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            } icon: {
                                if let icon = defaultFolderIcon {
                                    Image(nsImage: icon).resizable().frame(width: 16, height: 16)
                                } else {
                                    Image(systemName: "folder")
                                }
                            }
                            .help(folderURL.path(percentEncoded: false))
                        } else {
                            Text("None").foregroundStyle(.secondary)
                        }

                        Menu {
                            Button("Choose…") { chooseDefaultFolder() }
                            Button("Clear") { try? preferences.setDefaultFolderURL(nil) }
                                .disabled(preferences.defaultFolderURL == nil)
                        } label: {
                            Text(preferences.defaultFolderURL == nil ? "Choose…" : "Change")
                        } primaryAction: { chooseDefaultFolder() }
                            .fixedSize()
                    }
                }
            } footer: { SettingsFooter("Open and Save panels start in this folder.") }

            Section {
                LabeledContent("Autosave after") {
                    HStack(spacing: 4) {
                        Text("\(preferences.autosaveIntervalSeconds, specifier: "%.1f") seconds").monospacedDigit()
                        Stepper(
                            "Autosave after",
                            value: Binding(
                                get: { preferences.autosaveIntervalSeconds },
                                set: { preferences.setAutosaveIntervalSeconds($0) }
                            ),
                            in: PlainsongPreferences.minimumAutosaveIntervalSeconds ...
                                PlainsongPreferences.maximumAutosaveIntervalSeconds,
                            step: 0.5
                        )
                        .labelsHidden()
                    }
                }
            } footer: { SettingsFooter("Plainsong saves automatically once you pause typing for this long.") }

            if let updateSettings { UpdateSettingsSection(model: updateSettings) }
        }
        .formStyle(.grouped)
        .modifier(GeneralSettingsHeight(fitsContent: updateSettings != nil))
        .onAppear { refreshDefaultFolderIcon(for: preferences.defaultFolderURL) }
        .onChange(of: preferences.defaultFolderURL) { _, newURL in refreshDefaultFolderIcon(for: newURL) }
    }

    private func refreshDefaultFolderIcon(for url: URL?) {
        defaultFolderIcon = url.map { NSWorkspace.shared.icon(forFile: $0.path(percentEncoded: false)) }
    }

    private func chooseDefaultFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = preferences.defaultFolderURL
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? preferences.setDefaultFolderURL(url)
    }
}

/// Observes the updater model so Sparkle's permission prompt can move the toggles.
private struct UpdateSettingsSection: View {
    @ObservedObject var model: UpdateSettingsModel

    var body: some View {
        Section {
            Toggle("Automatically check for updates", isOn: Binding(
                get: { model.automaticallyChecksForUpdates },
                set: { model.setAutomaticallyChecksForUpdates($0) }
            ))
            Toggle("Automatically download and install updates", isOn: Binding(
                get: { model.automaticallyDownloadsUpdates },
                set: { model.setAutomaticallyDownloadsUpdates($0) }
            ))
            .disabled(!model.automaticallyChecksForUpdates)
            Toggle("Receive beta updates", isOn: Binding(
                get: { model.receivesBetaUpdates },
                set: { model.setReceivesBetaUpdates($0) }
            ))
        } footer: {
            SettingsFooter("Beta updates include prereleases. Automatic download stays off until you turn it on.")
        }
    }
}

/// Disabled builds keep the tuned height. With updates the pane sizes to its content,
/// at least 420pt. `fixedSize` goes outside the minimum frame: inside it, the Settings
/// window took the frame's 420pt while the form stayed taller, so the updates footer
/// was cut off with no scroll bar.
private struct GeneralSettingsHeight: ViewModifier {
    var fitsContent: Bool

    func body(content: Content) -> some View {
        if fitsContent {
            content.frame(minHeight: 420, alignment: .top).fixedSize(horizontal: false, vertical: true)
        } else {
            content.frame(height: 304)
        }
    }
}

private struct EditorSettingsPane: View {
    @ObservedObject var preferences: PlainsongPreferences

    private let fontChoices = [
        MarkdownSyntaxHighlighter.systemMonospacedFontName,
        "SF Mono", "Menlo", "Monaco", "Courier New",
    ]

    var body: some View {
        Form {
            Section {
                Picker("Font", selection: Binding(
                    get: { preferences.editorFontName },
                    set: { preferences.setEditorFontName($0) }
                )) {
                    ForEach(fontChoices, id: \.self) { Text($0).tag($0) }
                }

                LabeledContent("Size") {
                    HStack(spacing: 4) {
                        Text("\(Int(preferences.editorFontSize)) pt").monospacedDigit()
                        Stepper(
                            "Size",
                            value: Binding(
                                get: { preferences.editorFontSize },
                                set: { preferences.setEditorFontSize($0) }
                            ),
                            in: PlainsongPreferences.minimumEditorFontSize ...
                                PlainsongPreferences.maximumEditorFontSize,
                            step: 1
                        )
                        .labelsHidden()
                    }
                }

                EditorThemeSettings(preferences: preferences)

                Toggle("Show line numbers", isOn: Binding(
                    get: { preferences.showsLineNumbers },
                    set: { preferences.setShowsLineNumbers($0) }
                ))
            }

            Section {
                Toggle(isOn: Binding(
                    get: { preferences.typewriterSyncEnabled },
                    set: { preferences.setTypewriterSyncEnabled($0) }
                )) {
                    Text("Typewriter sync")
                    Text("Keep the editor and preview scrolled to the same place.")
                }
            }

            Section {
                Toggle(isOn: Binding(
                    get: { preferences.experimentalWYSIWYGEnabled },
                    set: { preferences.setExperimentalWYSIWYGEnabled($0) }
                )) {
                    Text("WYSIWYG mode")
                    Text("Experimental")
                }
            } footer: {
                SettingsFooter(
                    "Off by default and incomplete. Folds inline Markdown (headings, emphasis, " +
                        "inline code) as you type. Once enabled, cycle into it from the View menu " +
                        "(⌘⇧P); it falls back to source-only if the editor mechanism is unavailable. " +
                        "Source-only and source + preview remain the default modes."
                )
            }
        }
        .formStyle(.grouped)
        .frame(height: 468)
    }
}

struct EditorThemeSettings: View {
    @ObservedObject var preferences: PlainsongPreferences

    var body: some View {
        let choices = preferences.editorThemePickerSections
        Picker("Theme", selection: Binding(
            get: { preferences.editorThemeIdentifier },
            set: { preferences.selectEditorTheme(identifier: $0) }
        )) {
            Section("Built-in") { ForEach(choices.builtIn) { Text($0.name).tag($0.id) } }
            if !choices.imported.isEmpty {
                Section("Imported") { ForEach(choices.imported) { Text($0.name).tag($0.id) } }
            }
        }

        HStack {
            Button("Import Theme…") { importTheme() }
            Button("Reveal in Finder") { preferences.revealSelectedEditorTheme() }
                .disabled(!preferences.canManageSelectedEditorThemeFile)
            Button("Remove") { removeSelectedTheme() }
                .disabled(!preferences.canManageSelectedEditorThemeFile)
        }
    }

    private func importTheme() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        panel.prompt = "Import"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { _ = try preferences.importEditorTheme(from: url) } catch { EditorThemeFailureAlert.make(
            messageText: "Could not import theme",
            error: error
        ).runModal() }
    }

    private func removeSelectedTheme() {
        do { _ = try preferences.removeSelectedEditorTheme() } catch { EditorThemeFailureAlert.make(
            messageText: "Could not remove theme",
            error: error
        ).runModal() }
    }
}

@MainActor
enum EditorThemeFailureAlert {
    static func make(messageText: String, error: Error) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = messageText
        alert.informativeText = error.localizedDescription
        return alert
    }
}

private struct PreviewSettingsPane: View {
    @ObservedObject var preferences: PlainsongPreferences

    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: Binding(
                    get: { preferences.previewTheme },
                    set: { preferences.setPreviewTheme($0) }
                )) {
                    ForEach(PlainsongPreferences.PreviewTheme.allCases) { Text($0.displayName).tag($0) }
                }
            } footer: { SettingsFooter("Automatic follows the appearance chosen in General.") }

            Section {
                Toggle("Allow remote images", isOn: Binding(
                    get: { preferences.allowsRemoteImages },
                    set: { preferences.setAllowsRemoteImages($0) }
                ))
            } footer: {
                SettingsFooter("Loads images from HTTPS addresses. Scripts and other remote content stay blocked.")
            }

            Section {
                Picker("Line breaks", selection: Binding(
                    get: { preferences.previewLineBreaks },
                    set: { preferences.setPreviewLineBreaks($0) }
                )) {
                    ForEach(PreviewLineBreaks.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
            } footer: {
                SettingsFooter(
                    "How the preview, exported HTML and PDF, and printing show a single line break " +
                        "inside a paragraph. Standard Markdown shows it as a space. Your files are not changed."
                )
            }
        }
        .formStyle(.grouped)
        .frame(height: 330)
    }
}

private struct FilesSettingsPane: View {
    @ObservedObject var preferences: PlainsongPreferences

    var body: some View {
        Form {
            Section {
                TextField("Image folder", text: Binding(
                    get: { preferences.assetFolderRelativePath },
                    set: { preferences.setAssetFolderRelativePath($0) }
                ))
                .multilineTextAlignment(.trailing)
            } footer: {
                SettingsFooter("Pasted and dropped images are copied into this folder, relative to the document.")
            }

            Section {
                Picker("Default extension", selection: Binding(
                    get: { preferences.defaultFileExtension },
                    set: { preferences.setDefaultFileExtension($0) }
                )) {
                    ForEach(PlainsongPreferences.DefaultFileExtension.allCases) { Text($0.displayName).tag($0) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 220)
    }
}

private struct SettingsFooter: View {
    let text: String
    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
