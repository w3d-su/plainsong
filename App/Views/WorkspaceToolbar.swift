import SwiftUI

/// Window toolbar: layout switch, theme switcher, and inspector toggle (Xcode/Notes keep Open
/// and Save in the File menu). On macOS 26+ the system renders these as Liquid Glass groups.
struct WorkspaceToolbar: ToolbarContent {
    @ObservedObject var appState: AppState
    @Binding var isInspectorPresented: Bool

    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Picker("Layout", selection: layoutBinding) {
                Label("Source", systemImage: "doc.plaintext")
                    .tag(EditorLayoutMode.sourceOnly)
                Label("Source and Preview", systemImage: "rectangle.split.2x1")
                    .tag(EditorLayoutMode.sourcePreview)
                if appState.isExperimentalWYSIWYGAvailable {
                    Label("WYSIWYG (Experimental)", systemImage: "textformat")
                        .tag(EditorLayoutMode.wysiwyg)
                }
            }
            .pickerStyle(.segmented)
            .labelStyle(.iconOnly)
            .disabled(!appState.hasOpenDocument)
            .help("Choose editor layout (⌘⇧P cycles layouts)")
        }

        #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.fixed, placement: .primaryAction)
            }
        #endif

        ToolbarItem(placement: .primaryAction) {
            ThemeToolbarMenu(preferences: appState.preferences)
        }

        #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.fixed, placement: .primaryAction)
            }
        #endif

        ToolbarItem(placement: .primaryAction) {
            Button {
                isInspectorPresented.toggle()
            } label: {
                Label("Inspector", systemImage: "sidebar.trailing")
            }
            .disabled(!appState.hasOpenDocument)
            .help(isInspectorPresented ? "Hide Inspector" : "Show Inspector")
        }
    }

    private var layoutBinding: Binding<EditorLayoutMode> {
        Binding(
            get: { appState.layoutMode },
            set: { appState.setLayoutMode($0) }
        )
    }
}

private struct ThemeToolbarMenu: View {
    @ObservedObject var preferences: PlainsongPreferences

    var body: some View {
        let activeTheme = preferences.activeAppTheme
        Menu {
            ForEach(AppThemeRegistry.allThemes, id: \.id) { theme in
                Button {
                    preferences.setAppTheme(theme.id)
                } label: {
                    if preferences.appThemeID == theme.id {
                        Label("\(theme.badgeGlyph) \(theme.displayName)", systemImage: "checkmark")
                    } else {
                        Text("\(theme.badgeGlyph) \(theme.displayName)")
                    }
                }
            }

            Divider()

            Button {
                preferences.setThemeAnimationsEnabled(!preferences.themeAnimationsEnabled)
            } label: {
                if preferences.themeAnimationsEnabled {
                    Label("Theme Animations", systemImage: "checkmark")
                } else {
                    Text("Theme Animations")
                }
            }
            .disabled(!activeTheme.supportsAnimation)
        } label: {
            Label(
                "Theme",
                systemImage: activeTheme.usesASCIIChrome ? "sparkles" : "paintpalette"
            )
        }
        .help("Switch app theme (\(activeTheme.displayName))")
        .accessibilityIdentifier("plainsong.toolbar.themeMenu")
    }
}
