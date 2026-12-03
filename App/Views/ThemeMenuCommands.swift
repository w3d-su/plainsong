import EditorKit
import SwiftUI

/// Themes menu: built-in themes, the glass animation, and imported color themes.
struct ThemeMenuCommands: Commands {
    @ObservedObject var preferences: PlainsongPreferences

    var body: some Commands {
        CommandMenu("Themes") {
            let sections = preferences.editorThemePickerSections
            Section("Built-in") {
                ForEach(sections.builtIn) { choice in
                    themeToggle(choice)
                }
            }

            Toggle(isOn: Binding(
                get: { preferences.animatesThemeBackground },
                set: { preferences.setAnimatesThemeBackground($0) }
            )) {
                Text("Animate Background")
            }

            Divider()

            Button("Import Theme…") {
                EditorThemeFileActions.importTheme(into: preferences)
            }

            Button("Remove Theme") {
                EditorThemeFileActions.removeSelectedTheme(from: preferences)
            }
            .disabled(!preferences.canManageSelectedEditorThemeFile)

            if !sections.imported.isEmpty {
                Divider()
                Section("Imported") {
                    ForEach(sections.imported) { choice in
                        themeToggle(choice)
                    }
                }
            }
        }
    }

    private func themeToggle(_ choice: EditorThemeChoice) -> some View {
        Toggle(isOn: Binding(
            get: { preferences.editorThemeIdentifier == choice.id },
            set: { isOn in
                guard isOn else { return }
                preferences.selectEditorTheme(identifier: choice.id)
            }
        )) {
            Text(choice.name)
        }
    }
}
