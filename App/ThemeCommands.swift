import SwiftUI

/// The Themes menu, as in Typora: every theme with a check on the current one, the theme
/// background's animation toggle, and Import Theme…. Themes are app-wide preferences, so
/// this observes `PlainsongPreferences`, which publishes only when a setting changes.
struct ThemeCommands: Commands {
    @ObservedObject var preferences: PlainsongPreferences

    var body: some Commands {
        CommandMenu("Themes") {
            let sections = preferences.editorThemePickerSections
            ForEach(sections.builtIn) { choice in
                themeToggle(choice)
            }
            if !sections.imported.isEmpty {
                Divider()
                ForEach(sections.imported) { choice in
                    themeToggle(choice)
                }
            }

            Divider()

            Toggle("Animate Background", isOn: Binding(
                get: { preferences.themeBackgroundAnimationEnabled },
                set: { preferences.setThemeBackgroundAnimationEnabled($0) }
            ))
            .disabled(!preferences.drawsASCIIGlassBackdrop)

            Divider()

            Button("Import Theme…") {
                EditorThemeImportFlow.run(preferences: preferences)
            }
        }
    }

    private func themeToggle(_ choice: EditorThemeChoice) -> some View {
        Toggle(choice.name, isOn: Binding(
            get: { preferences.editorThemeIdentifier == choice.id },
            set: { isOn in
                guard isOn else { return }
                preferences.selectEditorTheme(identifier: choice.id)
            }
        ))
    }
}
