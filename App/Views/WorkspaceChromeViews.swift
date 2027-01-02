import AppKit
import EditorKit
import MarkdownCore
import PreviewKit
import SwiftUI

enum WorkspaceLayout {
    // 260 keeps a useful text column; Split also reserves a divider and 260 for Preview.
    // These are the widths the inspector collapses to protect. They are not window floors:
    // a narrower window squeezes Source and Preview evenly instead of refusing the resize.
    static let editorMinimum: CGFloat = 260
    static let previewMinimum: CGFloat = 260

    static func contentMinimum(preview: Bool) -> CGFloat {
        editorMinimum + (preview ? 1 + previewMinimum : 0)
    }
}

extension View {
    /// A chrome row (jump bar, notice, Find bar, status bar) in a document column that can be
    /// narrower than the row's own minimum, since the window has no minimum size. The row
    /// takes at most the column's width, so it cannot widen the column's stack and push the
    /// panes off-center; overflow runs off the trailing edge, which the column clips.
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

    /// Liquid Glass on macOS 26+, the regular material before it.
    ///
    /// Standard controls (toolbars, sidebars, segmented pickers) pick up glass on their own;
    /// this is only for Plainsong's own floating surfaces such as notice cards and the
    /// sidebar's bottom controls. The glass branch also needs the macOS 26 SDK (Swift 6.2),
    /// so older toolchains such as CI's Xcode 16 compile only the material fallback.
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

    /// Debug-only frame marker. It must not participate in hit testing, or it can swallow
    /// the inspector handle's drag.
    private final class WorkspaceFrameProbeView: NSView {
        override func hitTest(_: NSPoint) -> NSView? {
            nil
        }
    }
#endif

/// The system sidebar material for the pre-macOS 27 shell, so its fixed-width sidebar picks
/// up the same translucency, desktop tinting, and inactive-window dimming as Finder and Mail.
///
/// macOS 27+ uses `NavigationSplitView`, whose sidebar the system draws as Liquid Glass.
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

/// The editor theme's backdrop behind the document column (project-reference.md §11): nothing for a
/// theme that paints its own background, the glass for a glass theme.
///
/// The editor and the live preview are transparent over it, so both panes, the jump bar,
/// the status bar and the inspector read as one pane of glass. It never takes clicks or
/// accessibility focus.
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

/// One view across theme switches, so changing between glass themes recolors the glass
/// in place instead of rebuilding the blur.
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

/// Detail column with no document: Open… plus the most recent items.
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

/// Quiet bottom bar with document counts; the file type lives in the jump bar.
///
/// Observes the session itself: counts change while typing, and `AppState` does not republish them.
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

/// Window toolbar: layout switch and inspector toggle (Xcode/Notes keep Open and Save in the
/// File menu). On macOS 26+ the system renders these as Liquid Glass groups.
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

/// Owns a workspace's `PreviewController`, created the first time the preview pane is in the
/// view tree (`docs/decisions/2026-10-22-preview-webview-lifecycle.md`).
///
/// Creating the controller creates its `WKWebView`, and WebKit starts a WebContent process
/// for the bundled page, so a workspace kept in the source-only layout no longer pays for
/// one. Once created, the controller lives as long as the workspace view, as before: hiding
/// the pane keeps the page and its DOM, so showing it again renders nothing new.
///
/// Not observable on purpose: creating the controller during a body evaluation must not
/// publish a change from within that update.
@MainActor
final class LazyPreviewController: ObservableObject {
    private(set) var controller: PreviewController?

    /// The controller, created and passed to `configure` on the first call.
    func controller(configure: (PreviewController) -> Void) -> PreviewController {
        if let controller { return controller }
        let created = PreviewController()
        configure(created)
        controller = created
        return created
    }
}
