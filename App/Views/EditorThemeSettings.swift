import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct EditorThemeSettings: View {
    @ObservedObject var preferences: PlainsongPreferences

    var body: some View {
        let choices = preferences.editorThemePickerSections
        Picker("Theme", selection: Binding(
            get: { preferences.editorThemeIdentifier },
            set: { preferences.selectEditorTheme(identifier: $0) }
        )) {
            Section("Built-in") {
                ForEach(choices.builtIn) { choice in
                    Text(choice.name).tag(choice.id)
                }
            }
            if !choices.imported.isEmpty {
                Section("Imported") {
                    ForEach(choices.imported) { choice in
                        Text(choice.name).tag(choice.id)
                    }
                }
            }
        }

        HStack {
            Button("Import Theme…") {
                EditorThemeImportFlow.run(preferences: preferences)
            }
            Button("Reveal in Finder") {
                preferences.revealSelectedEditorTheme()
            }
            .disabled(!preferences.canManageSelectedEditorThemeFile)
            Button("Remove") {
                removeSelectedTheme()
            }
            .disabled(!preferences.canManageSelectedEditorThemeFile)
        }

        Toggle(isOn: Binding(
            get: { preferences.themeBackgroundAnimationEnabled },
            set: { preferences.setThemeBackgroundAnimationEnabled($0) }
        )) {
            Text("Animate theme background")
            Text("ASCII Glass. The backdrop also holds still for Reduce Motion, Low Power Mode, or a hidden window.")
        }
        .disabled(!preferences.drawsASCIIGlassBackdrop)
    }

    private func removeSelectedTheme() {
        do {
            _ = try preferences.removeSelectedEditorTheme()
        } catch {
            EditorThemeFailureAlert.make(messageText: "Could not remove theme", error: error).runModal()
        }
    }
}

/// Import Theme… shared by Settings and the Themes menu.
@MainActor
enum EditorThemeImportFlow {
    static func run(preferences: PlainsongPreferences) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        panel.prompt = "Import"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            _ = try preferences.importEditorTheme(from: url)
        } catch {
            EditorThemeFailureAlert.make(messageText: "Could not import theme", error: error).runModal()
        }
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
