import SwiftUI

/// View ▸ Appearance and View ▸ Editor Theme: quick switches for the preferences that
/// Settings › General and Settings › Editor edit (project-reference.md §11).
///
/// Its own observed view, so a preference publish refreshes these two submenus while the
/// rest of the menu keeps observing only `MenuBarState`. Both are app-global settings, so
/// they stay enabled with no document open and while Settings is key.
struct ThemeMenus: View {
    @ObservedObject var preferences: PlainsongPreferences

    var body: some View {
        Picker("Appearance", selection: Binding(
            get: { preferences.appAppearance },
            set: { preferences.setAppAppearance($0) }
        )) {
            ForEach(AppAppearance.allCases) { appearance in
                Text(appearance.displayName).tag(appearance)
            }
        }
        .pickerStyle(.menu)

        let choices = preferences.editorThemePickerSections
        Picker("Editor Theme", selection: Binding(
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
        .pickerStyle(.menu)
    }
}
