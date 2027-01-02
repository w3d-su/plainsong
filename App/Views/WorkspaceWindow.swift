import AppKit
import MarkdownCore
import SwiftUI

/// Main window: native split view on macOS 27+ (fixed `HStack` shell before, R17), the
/// document column, and an Xcode-style inspector column.
///
/// Inspector intent and width are scene state. Visibility is derived from the document
/// column (`docs/window-state-gates.md` §10.1). The window sets no minimum size of its own:
/// the inspector auto-collapses when the document column cannot fit it beside the Source
/// and Preview widths, and a column narrower than those squeezes and clips the panes.
struct WorkspaceWindow: View {
    @SceneStorage("plainsong.inspectorPresented") private var storedInspectorPresented = true
    @SceneStorage("plainsong.inspectorWidth") private var storedInspectorWidth = InspectorLayout.defaultWidth
    var shellOverride: WorkspaceShell = .automatic
    var inspectorIntentOverride: Binding<Bool>?
    var inspectorWidthOverride: Binding<Double>?
    var inspectorVisibilityOverride: InspectorVisibility?
    var sidebarIdealWidth: CGFloat = 256
    var sidebarMinimumWidth: CGFloat = 220

    var body: some View {
        WorkspaceWindowContent(
            inspectorIntent: inspectorIntentOverride ?? $storedInspectorPresented,
            inspectorWidth: inspectorWidthOverride ?? $storedInspectorWidth,
            shellOverride: shellOverride,
            sidebarIdealWidth: sidebarIdealWidth,
            sidebarMinimumWidth: sidebarMinimumWidth,
            visibility: inspectorVisibilityOverride
        )
    }
}

enum WorkspaceShell { case automatic, fixed, split }

private struct WorkspaceWindowContent: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.workspaceOwnerClaimToken) private var ownerClaimToken
    @Binding var inspectorIntent: Bool
    @Binding var inspectorWidth: Double
    let shellOverride: WorkspaceShell
    let sidebarIdealWidth: CGFloat
    let sidebarMinimumWidth: CGFloat
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    @State private var hostWindow = HostWindowReference()
    @StateObject private var inspectorVisibility: InspectorVisibility
    /// Drops superseded geometry updates so a late publish cannot collapse a newer width.
    @State private var inspectorLayoutGeneration = 0

    init(
        inspectorIntent: Binding<Bool>,
        inspectorWidth: Binding<Double>,
        shellOverride: WorkspaceShell,
        sidebarIdealWidth: CGFloat,
        sidebarMinimumWidth: CGFloat,
        visibility: InspectorVisibility?
    ) {
        _inspectorIntent = inspectorIntent
        _inspectorWidth = inspectorWidth
        self.shellOverride = shellOverride
        self.sidebarIdealWidth = sidebarIdealWidth
        self.sidebarMinimumWidth = sidebarMinimumWidth
        _inspectorVisibility = StateObject(
            wrappedValue: visibility ?? InspectorVisibility(userIntent: inspectorIntent.wrappedValue)
        )
    }

    var body: some View {
        shell
            .navigationTitle(documentTitle)
            .navigationSubtitle(documentSubtitle)
            .toolbar {
                WorkspaceToolbar(
                    appState: appState,
                    isInspectorPresented: Binding(
                        get: { inspectorVisibility.isPresented },
                        set: { _ in inspectorVisibility.toggle() }
                    )
                )
            }
            .onChange(of: inspectorVisibility.userIntent) { _, intent in inspectorIntent = intent }
            .onChange(of: inspectorIntent) { _, intent in inspectorVisibility.setUserIntent(intent) }
            .onChange(of: isSidebarHidden) { _, hidden in
                if let window = hostWindow.window { appState.setWorkspaceSidebarHidden(hidden, in: window) }
            }
            .alert(appState.windowState.presentedError?.title ?? "Error", isPresented: errorIsPresented) {
                if let showWindow = appState.windowState.presentedError?.showWindow {
                    Button("Show") {
                        showWindow()
                        appState.dismissError()
                    }
                }
                Button("OK") { appState.dismissError() }
            } message: { Text(appState.windowState.presentedError?.message ?? "") }
            .background(
                WindowMetadataAccessor(
                    session: appState.shownSession,
                    onWindow: { [inspectorVisibility, hostWindow, appState, isSidebarHidden, ownerClaimToken] window in
                        inspectorVisibility.attach(to: window)
                        hostWindow.window = window
                        appState.setWorkspaceSidebarHidden(isSidebarHidden, in: window)
                        KeyWindowRouter.shared.attach(window, to: appState, ownerClaimToken: ownerClaimToken)
                    }
                )
            )
            .task {
                await Task.yield()
                appState.restoreLastOpenedFileIfNeeded()
                #if DEBUG
                    appState.showExportHTMLFeedbackSmokeIfRequested()
                #endif
            }
    }

    /// R17: on macOS 15, STTextView's layout re-requests Update Constraints through the split
    /// view's constraint-based host until AppKit throws (large documents and 10,000-match Find
    /// on the CI runner). The split view is verified only on macOS 27, so everything earlier
    /// keeps the fixed-width `HStack` shell that predates it.
    @ViewBuilder
    private var shell: some View {
        if #available(macOS 27.0, *), shellOverride != .fixed {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                WorkspaceSidebar()
                    .navigationSplitViewColumnWidth(min: sidebarMinimumWidth, ideal: sidebarIdealWidth, max: 320)
                    .workspaceFrameProbe("sidebar")
            } detail: { documentColumn }
                .onChange(of: appState.windowState.workspaceSearchUI.focusRequestID) { _, _ in
                    // ⇧⌘F focuses the Search query field, which a hidden sidebar keeps offscreen.
                    if isSidebarHidden, appState.isWorkspaceSearchFocusKeyWindow(hostWindow.window) {
                        columnVisibility = .all
                    }
                }
        } else {
            HStack(spacing: 0) {
                WorkspaceSidebar()
                    .frame(width: 256)
                    .workspaceFrameProbe("sidebar")
                    .background(SidebarMaterialBackground().ignoresSafeArea())
                Divider()
                documentColumn
            }
        }
    }

    private var documentColumn: some View {
        GeometryReader { proxy in
            let contentMinimum = WorkspaceLayout.contentMinimum(preview: appState.isPreviewVisible)
            // swiftlint:disable:next redundant_discardable_let
            let _ = inspectorVisibility.recordLayout(
                availableWidth: proxy.size.width,
                inspectorWidth: inspectorWidth,
                contentMinimum: contentMinimum,
                hasDocument: appState.hasOpenDocument
            )
            let reserved = CGFloat(InspectorLayout.clamped(inspectorWidth) + InspectorLayout.handleWidth)
            // Geometry and the open document gate hiding in this same pass; a closed
            // document must not leave the inspector drawn while the publish catches up.
            let presented = inspectorVisibility.isPresented
                && appState.hasOpenDocument
                && proxy.size.width >= contentMinimum + reserved
            HStack(spacing: 0) {
                detail
                    .frame(
                        width: max(0, proxy.size.width - (presented ? reserved : 0)),
                        height: proxy.size.height,
                        alignment: .top
                    )
                    .clipped()
                if presented {
                    InspectorColumn(
                        width: $inspectorWidth,
                        availableWidth: proxy.size.width,
                        contentMinimum: contentMinimum
                    ) { WorkspaceInspector() }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .workspaceFrameProbe("document")
            .onAppear { publishInspectorLayout(width: proxy.size.width) }
            .onChange(of: proxy.size.width) { _, width in publishInspectorLayout(width: width) }
            .onChange(of: inspectorWidth) { _, _ in publishInspectorLayout(width: proxy.size.width) }
            .onChange(of: appState.isPreviewVisible) { _, _ in publishInspectorLayout(width: proxy.size.width) }
            .onChange(of: appState.hasOpenDocument) { _, _ in publishInspectorLayout(width: proxy.size.width) }
        }
        .background { ThemeBackdropBackground(backdrop: appState.preferences.themeBackdrop).ignoresSafeArea() }
    }

    /// Records the column immediately and publishes visibility on the next turn, so a view
    /// update does not publish and Show still sees the latest width.
    private func publishInspectorLayout(width: CGFloat) {
        inspectorVisibility.recordLayout(
            availableWidth: width,
            inspectorWidth: inspectorWidth,
            contentMinimum: WorkspaceLayout.contentMinimum(preview: appState.isPreviewVisible),
            hasDocument: appState.hasOpenDocument
        )
        inspectorLayoutGeneration += 1
        let generation = inspectorLayoutGeneration
        Task { @MainActor in
            await Task.yield()
            guard generation == inspectorLayoutGeneration else { return }
            inspectorVisibility.applyRecordedLayout()
        }
    }

    private var isSidebarHidden: Bool {
        columnVisibility == .detailOnly
    }

    private var detail: some View {
        VStack(spacing: 0) {
            ExportHTMLStatusBanner().columnRow()
            if appState.workspaceMutationRecoveryBannerPlacement == .global {
                WorkspaceMutationRecoveryBanner().columnRow()
            }
            GeometryReader { proxy in
                Group {
                    if appState.hasOpenDocument { EditorWorkspace() } else { EmptyEditorState() }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
    }

    private var documentTitle: String {
        if let fileURL = appState.shownSession.fileURL { return fileURL.lastPathComponent }
        if appState.hasOpenDocument { return "Untitled" }
        return appState.workspaceRootURL?.lastPathComponent ?? "Plainsong"
    }

    private var documentSubtitle: String {
        guard appState.hasOpenDocument else { return "" }
        return appState.workspaceRootURL?.lastPathComponent
            ?? appState.shownSession.fileURL?.deletingLastPathComponent().lastPathComponent ?? ""
    }

    private var errorIsPresented: Binding<Bool> {
        Binding(get: { appState.windowState.presentedError != nil }, set: { if !$0 { appState.dismissError() } })
    }
}

/// The window hosting one workspace window's content, held weakly: the window owns the view.
@MainActor
private final class HostWindowReference {
    weak var window: NSWindow?
}

/// Registers the workspace window for export and mirrors document state onto it.
///
/// The title comes from `navigationTitle`/`navigationSubtitle`; this only owns the window
/// identifier, the proxy icon (`representedURL`), and the edited dot.
struct WindowMetadataAccessor: NSViewRepresentable {
    /// Observed here, so the edited dot follows the session without a window-wide update.
    @ObservedObject var session: DocumentSession
    /// Hands the hosting window to window-scoped chrome (the inspector's menu routing).
    var onWindow: (NSWindow) -> Void = { _ in }

    func makeNSView(context _: Context) -> MetadataView {
        let view = MetadataView()
        view.update(representedURL: session.fileURL, isDocumentEdited: session.isDirty, onWindow: onWindow)
        return view
    }

    func updateNSView(_ nsView: MetadataView, context _: Context) {
        nsView.update(representedURL: session.fileURL, isDocumentEdited: session.isDirty, onWindow: onWindow)
    }

    @MainActor
    final class MetadataView: NSView {
        private var pendingURL: URL?
        private var pendingEdited = false
        private var onWindow: ((NSWindow) -> Void)?
        private weak var lastAppliedWindow: NSWindow?
        private var lastAppliedURL: URL?
        private var lastAppliedEdited: Bool?
        private var applyTask: Task<Void, Never>?

        func update(representedURL: URL?, isDocumentEdited: Bool, onWindow: @escaping (NSWindow) -> Void) {
            self.onWindow = onWindow
            let changed = pendingURL != representedURL || pendingEdited != isDocumentEdited
                || lastAppliedWindow !== window || lastAppliedURL != representedURL || lastAppliedEdited !=
                isDocumentEdited
            pendingURL = representedURL
            pendingEdited = isDocumentEdited
            guard changed else { return }
            scheduleApply()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleApply()
        }

        private func scheduleApply() {
            applyTask?.cancel()
            applyTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled, let window else { return }
                applyTask = nil
                if window.identifier != AppState.exportHTMLWorkspaceWindowIdentifier {
                    window.identifier = AppState.exportHTMLWorkspaceWindowIdentifier
                    NotificationCenter.default.post(name: AppState.exportHTMLWindowRegistered, object: window)
                }
                if lastAppliedWindow !== window || lastAppliedURL != pendingURL { window.representedURL = pendingURL }
                if lastAppliedWindow !== window || lastAppliedEdited != pendingEdited {
                    window.isDocumentEdited = pendingEdited
                }
                let windowChanged = lastAppliedWindow !== window
                lastAppliedWindow = window
                lastAppliedURL = pendingURL
                lastAppliedEdited = pendingEdited
                if windowChanged { onWindow?(window) }
            }
        }

        deinit { applyTask?.cancel() }
    }
}

#Preview {
    WorkspaceWindow().environmentObject(AppState())
}
