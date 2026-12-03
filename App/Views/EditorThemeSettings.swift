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

        Toggle(isOn: Binding(
            get: { preferences.animatesThemeBackground },
            set: { preferences.setAnimatesThemeBackground($0) }
        )) {
            Text("Animate background")
            Text("Moves the ASCII Glass field. Reduce Motion, Low Power Mode, and a hidden window hold a still frame.")
        }

        HStack {
            Button("Import Theme…") {
                importTheme()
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
    }

    private func importTheme() {
        EditorThemeFileActions.importTheme(into: preferences)
    }

    private func removeSelectedTheme() {
        EditorThemeFileActions.removeSelectedTheme(from: preferences)
    }
}

@MainActor
enum EditorThemeFileActions {
    static func importTheme(into preferences: PlainsongPreferences) {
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

    static func removeSelectedTheme(from preferences: PlainsongPreferences) {
        do {
            _ = try preferences.removeSelectedEditorTheme()
        } catch {
            EditorThemeFailureAlert.make(messageText: "Could not remove theme", error: error).runModal()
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
