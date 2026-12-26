import AppKit
import EditorKit
import MarkdownCore
import PreviewKit
import SwiftUI

enum WorkspaceLayout {
    static let editorMinimum: CGFloat = 260
    static let previewMinimum: CGFloat = 260

    static func contentMinimum(preview: Bool) -> CGFloat {
        editorMinimum + (preview ? 1 + previewMinimum : 0)
    }
}

extension View {
    func columnRow() -> some View {
        frame(minWidth: 0, alignment: .leading)
    }

    @ViewBuilder func workspaceFrameProbe(_ name: String) -> some View {
        #if DEBUG
            background(WorkspaceFrameProbe(name: name))
        #else
            self
        #endif
    }

    @ViewBuilder
    func plainsongGlass(tint: Color? = nil, in shape: some Shape) -> some View {
        #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                glassEffect(.regular.tint(tint), in: shape)
            } else {
                plainsongMaterialBackground(tint: tint, in: shape)
            }
        #else
            plainsongMaterialBackground(tint: tint, in: shape)
        #endif
    }

    private func plainsongMaterialBackground(tint: Color?, in shape: some Shape) -> some View {
        background {
            ZStack {
                shape.fill(.regularMaterial)
                if let tint { shape.fill(tint) }
            }
        }
    }
}

#if DEBUG
    private struct WorkspaceFrameProbe: NSViewRepresentable {
        let name: String
        func makeNSView(context _: Context) -> WorkspaceFrameProbeView {
            let view = WorkspaceFrameProbeView()
            view.identifier = NSUserInterfaceItemIdentifier("plainsong.layout.\(name)")
            return view
        }

        func updateNSView(_: WorkspaceFrameProbeView, context _: Context) {}
    }

    private final class WorkspaceFrameProbeView: NSView {
        override func hitTest(_: NSPoint) -> NSView? {
            nil
        }
    }
#endif

struct SidebarMaterialBackground: NSViewRepresentable {
    func makeNSView(context _: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_: NSVisualEffectView, context _: Context) {}
}

struct ThemeBackdropBackground: View {
    let backdrop: EditorThemeBackdrop

    var body: some View {
        switch backdrop {
        case .none: EmptyView()
        case let .glass(theme, style):
            GlassBackdrop(theme: theme, style: style)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
    }
}

private struct GlassBackdrop: NSViewRepresentable {
    let theme: GlassTheme
    let style: GlassBackdropView.Style

    func makeNSView(context _: Context) -> GlassBackdropView {
        GlassBackdropView(theme: theme, style: style)
    }

    func updateNSView(_ view: GlassBackdropView, context _: Context) {
        if view.theme != theme { view.theme = theme }
        if view.style != style { view.style = style }
    }
}

struct EmptyEditorState: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        ContentUnavailableView {
            Label("No Document", systemImage: "doc.text")
        } description: {
            Text("Open a Markdown or MDX file, or a folder of posts.")
        } actions: {
            VStack(spacing: 14) {
                Button("Open…") { appState.openFile() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                let recentURLs = Array(appState.registry.recentItemURLs.prefix(5))
                if !recentURLs.isEmpty {
                    VStack(spacing: 2) {
                        Text("Recent")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.bottom, 2)
                        ForEach(recentURLs, id: \.self) { url in
                            Button { appState.openExternalFile(url) } label: {
                                Label(url.lastPathComponent, systemImage: url.hasDirectoryPath ? "folder" : "doc.text")
                            }
                            .buttonStyle(.link)
                            .help(url.path(percentEncoded: false))
                        }
                    }
                }
            }
        }
    }
}

struct WorkspaceStatusBar: View {
    @ObservedObject var session: DocumentSession

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if let statistics = session.availableStatistics {
                    Text("\(statistics.lineCount) lines")
                    Text("·").foregroundStyle(.tertiary)
                    Text("\(statistics.wordCount) words")
                    Text("·").foregroundStyle(.tertiary)
                    Text("\(statistics.characterCount) characters")
                } else {
                    Text("Counting…")
                }
            }
            .fixedSize()
            Spacer()
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 24)
        .accessibilityElement(children: .combine)
    }
}

struct WorkspaceToolbar: ToolbarContent {
    @ObservedObject var appState: AppState
    @Binding var isInspectorPresented: Bool

    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Picker("Layout", selection: Binding(get: { appState.layoutMode }, set: { appState.setLayoutMode($0) })) {
                Label("Source", systemImage: "doc.plaintext").tag(EditorLayoutMode.sourceOnly)
                Label("Source and Preview", systemImage: "rectangle.split.2x1").tag(EditorLayoutMode.sourcePreview)
                if appState.isExperimentalWYSIWYGAvailable {
                    Label("WYSIWYG (Experimental)", systemImage: "textformat").tag(EditorLayoutMode.wysiwyg)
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
            Button { isInspectorPresented.toggle() } label: { Label("Inspector", systemImage: "sidebar.trailing") }
                .disabled(!appState.hasOpenDocument)
                .help(isInspectorPresented ? "Hide Inspector" : "Show Inspector")
        }
    }
}

@MainActor
final class LazyPreviewController: ObservableObject {
    private(set) var controller: PreviewController?

    func controller(configure: (PreviewController) -> Void) -> PreviewController {
        if let controller { return controller }
        let created = PreviewController()
        configure(created)
        controller = created
        return created
    }
}
