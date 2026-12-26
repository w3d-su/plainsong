import AppKit
import SwiftUI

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
                    representedURL: appState.shownSession.fileURL,
                    isDocumentEdited: appState.shownSession.isDirty,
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

    @ViewBuilder
    private var shell: some View {
        if #available(macOS 27.0, *), shellOverride != .fixed {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                WorkspaceSidebar()
                    .navigationSplitViewColumnWidth(min: sidebarMinimumWidth, ideal: sidebarIdealWidth, max: 320)
                    .workspaceFrameProbe("sidebar")
            } detail: { documentColumn }
                .onChange(of: appState.windowState.workspaceSearchUI.focusRequestID) { _, _ in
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

@MainActor
private final class HostWindowReference {
    weak var window: NSWindow?
}

struct WindowMetadataAccessor: NSViewRepresentable {
    let representedURL: URL?
    let isDocumentEdited: Bool
    var onWindow: (NSWindow) -> Void = { _ in }

    func makeNSView(context _: Context) -> MetadataView {
        let view = MetadataView()
        view.update(representedURL: representedURL, isDocumentEdited: isDocumentEdited, onWindow: onWindow)
        return view
    }

    func updateNSView(_ nsView: MetadataView, context _: Context) {
        nsView.update(representedURL: representedURL, isDocumentEdited: isDocumentEdited, onWindow: onWindow)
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
