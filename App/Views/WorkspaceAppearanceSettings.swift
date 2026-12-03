import SwiftUI

struct WorkspaceAppearanceSettings: View {
    @ObservedObject var preferences: PlainsongPreferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            PhosphorTide()
                .environment(\.animatesTide, preferences.workspaceTheme == .phosphorTide && preferences.animatesTide)
                .frame(height: 148)
                .overlay(alignment: .topLeading) {
                    Text(WorkspaceTheme.phosphorTide.title)
                        .font(.system(.title3, design: .monospaced).weight(.semibold))
                        .padding(16)
                }
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .padding([.top, .horizontal], 20)

            Form {
                Section {
                    Picker("Workspace theme", selection: Binding(
                        get: { preferences.workspaceTheme },
                        set: { preferences.setWorkspaceTheme($0) }
                    )) {
                        ForEach(WorkspaceTheme.allCases, id: \.self) { theme in
                            Text(theme.title).tag(theme)
                        }
                    }
                    .accessibilityLabel("Workspace theme")
                    .accessibilityIdentifier("plainsong.appearance.workspaceTheme")
                    Toggle("Animate tide", isOn: Binding(
                        get: { preferences.animatesTide },
                        set: { preferences.setAnimatesTide($0) }
                    ))
                    .disabled(preferences.workspaceTheme == .native || reduceMotion)
                    .accessibilityLabel("Animate tide")
                } footer: {
                    if reduceMotion {
                        Text("Reduce Motion is on in System Settings.")
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(height: 316)
    }
}
