import SwiftUI

/// Detail column with no document: Open… plus the most recent items.
struct EmptyEditorState: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if theme == .phosphorTide {
            ZStack(alignment: .leading) {
                PhosphorTide()
                ViewThatFits(in: .vertical) {
                    glassCard
                    ScrollView { glassCard }
                }
                .frame(maxWidth: 360)
                .padding(.horizontal, 24)
            }
        } else {
            ContentUnavailableView {
                Label("No Document", systemImage: "doc.text")
            } description: {
                prompt
            } actions: {
                actions
            }
        }
    }

    private var prompt: some View {
        Text("Open a Markdown or MDX file, or a folder of posts.")
    }

    private var glassCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("No Document", systemImage: "doc.text")
                .font(.system(.title2, design: .monospaced).weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            prompt.foregroundStyle(.secondary)
            actions
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            let panel = RoundedRectangle(cornerRadius: 18)
            if reduceTransparency || contrast == .increased {
                panel.fill(Color(nsColor: .windowBackgroundColor))
            } else {
                panel.fill(.regularMaterial)
            }
            panel.strokeBorder(.primary.opacity(contrast == .increased ? 0.6 : 0.16))
        }
    }

    private var actions: some View {
        VStack(alignment: theme == .phosphorTide ? .leading : .center, spacing: 14) {
            Button("Open…") {
                appState.openFile()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            if !recentURLs.isEmpty {
                VStack(spacing: 2) {
                    Text("Recent")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 2)

                    ForEach(recentURLs, id: \.self) { url in
                        Button {
                            appState.openExternalFile(url)
                        } label: {
                            Label(url.lastPathComponent, systemImage: url.hasDirectoryPath ? "folder" : "doc.text")
                        }
                        .buttonStyle(.link)
                        .help(url.path(percentEncoded: false))
                    }
                }
            }
        }
    }

    private var recentURLs: [URL] {
        Array(appState.recentItemURLs.prefix(5))
    }
}
