import AppKit
import SwiftUI

struct WindowFacadeRoot: View {
    @Environment(\.openWindow) private var openWindow
    @StateObject private var holder: WindowFacadeHolder
    init(owner: AppState) {
        _holder = StateObject(wrappedValue: WindowFacadeHolder(owner: owner))
    }

    var body: some View {
        let reopener = WorkspaceSceneReopener.shared
        WorkspaceWindow(ownerClaimToken: holder.ownerClaimToken).environmentObject(holder.facade)
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
            .onOpenURL { url in
                let open = { openWindow(id: WorkspaceSceneReopener.sceneID) }
                if WindowOpenAdmission.admits(holder.facade.windowState)
                    || KeyWindowRouter.shared.home(for: holder.facade.registry) != nil
                { holder.facade.openExternalFile(url) } else {
                    reopener.performFileCommand(openScene: open) { $0.openExternalFile(url) }
                }
            }
            .onAppear { reopener.installOpenScene { openWindow(id: WorkspaceSceneReopener.sceneID) } }
    }
}

struct WorkspaceWindow: View {
    @SceneStorage("plainsong.inspectorPresented") private var storedInspectorPresented = true
    @SceneStorage("plainsong.inspectorWidth") private var storedInspectorWidth = InspectorLayout.defaultWidth
    var shellOverride: WorkspaceShell = .automatic
    var inspectorIntentOverride: Binding<Bool>?, inspectorWidthOverride: Binding<Double>?
    var inspectorVisibilityOverride: InspectorVisibility?
    var sidebarIdealWidth: CGFloat = 256, sidebarMinimumWidth: CGFloat = 220, ownerClaimToken: UUID?

    var body: some View {
        WorkspaceWindowContent(intent: inspectorIntentOverride ?? $storedInspectorPresented,
                               width: inspectorWidthOverride ?? $storedInspectorWidth, shell: shellOverride,
                               idealW: sidebarIdealWidth, minW: sidebarMinimumWidth,
                               vis: inspectorVisibilityOverride, token: ownerClaimToken)
    }
}

enum WorkspaceShell { case automatic, fixed, split }

private struct WorkspaceWindowContent: View {
    private struct LayoutKey: Equatable { let wd: CGFloat, iw: Double, pv: Bool, doc: Bool }

    @EnvironmentObject private var appState: AppState
    @Binding var inspectorIntent: Bool
    @Binding var inspectorWidth: Double
    let shellOverride: WorkspaceShell, sidebarIdealWidth: CGFloat, sidebarMinimumWidth: CGFloat, ownerClaimToken: UUID?
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    @State private var hostWindow = HostWindowReference()
    @StateObject private var inspectorVisibility: InspectorVisibility
    @State private var inspectorLayoutGeneration = 0

    init(
        intent: Binding<Bool>, width: Binding<Double>, shell: WorkspaceShell,
        idealW: CGFloat, minW: CGFloat, vis: InspectorVisibility?, token: UUID?
    ) {
        _inspectorIntent = intent; _inspectorWidth = width; shellOverride = shell; sidebarIdealWidth = idealW
        sidebarMinimumWidth = minW; ownerClaimToken = token
        _inspectorVisibility = StateObject(wrappedValue: vis ?? .init(userIntent: intent.wrappedValue))
    }

    var body: some View {
        let vis = inspectorVisibility, err = appState.windowState.presentedError,
            hidden = columnVisibility == .detailOnly
        let token = ownerClaimToken, ses = appState.shownSession; let title = ses.fileURL?.lastPathComponent
            ?? (appState.hasOpenDocument ? "Untitled" : appState.workspaceRootURL?.lastPathComponent ?? "Plainsong")
        let subtitle = !appState.hasOpenDocument ? "" : appState.workspaceRootURL?.lastPathComponent
            ?? ses.fileURL?.deletingLastPathComponent().lastPathComponent ?? ""
        let errOn = Binding(
            get: { appState.windowState.presentedError != nil },
            set: { if !$0 { appState.dismissError() } }
        )
        let meta = NSViewBox(make: WindowMetadataView.init, update: { vw in
            vw.update(url: ses.fileURL, edited: ses.isDirty) { win in
                vis.attach(to: win); hostWindow.window = win; appState.setWorkspaceSidebarHidden(hidden, in: win)
                KeyWindowRouter.shared.attach(win, to: appState, ownerClaimToken: token)
            }
        })
        let docColumn = GeometryReader { proxy in
            let wd = proxy.size.width, ht = proxy.size.height
            let minW = WorkspaceLayout.contentMinimum(preview: appState.isPreviewVisible)
            // swiftlint:disable:next redundant_discardable_let
            let _ = vis.recordLayout(availableWidth: wd, inspectorWidth: inspectorWidth, contentMinimum: minW,
                                     hasDocument: appState.hasOpenDocument)
            let res = CGFloat(InspectorLayout.clamped(inspectorWidth) + InspectorLayout.handleWidth)
            let shown = vis.isPresented && appState.hasOpenDocument && wd >= minW + res
            let key = LayoutKey(
                wd: wd,
                iw: inspectorWidth,
                pv: appState.isPreviewVisible,
                doc: appState.hasOpenDocument
            )
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    ExportHTMLStatusBanner().columnRow()
                    if appState.workspaceMutationRecoveryBannerPlacement == .global {
                        WorkspaceMutationRecoveryBanner().columnRow()
                    }
                    GeometryReader { inner in
                        Group { if appState.hasOpenDocument { EditorWorkspace() } else { emptyEditor } }
                            .frame(width: inner.size.width, height: inner.size.height)
                    }
                }.frame(width: max(0, wd - (shown ? res : 0)), height: ht, alignment: .top).clipped()
                if shown { InspectorColumn(width: $inspectorWidth, availableWidth: wd, contentMinimum: minW) }
            }.frame(width: wd, height: ht).workspaceFrameProbe("document")
                .onChange(of: key, initial: true) { _, next in
                    let mn = WorkspaceLayout.contentMinimum(preview: appState.isPreviewVisible)
                    vis.recordLayout(availableWidth: next.wd, inspectorWidth: inspectorWidth, contentMinimum: mn,
                                     hasDocument: appState.hasOpenDocument)
                    inspectorLayoutGeneration += 1; let gen = inspectorLayoutGeneration
                    Task { @MainActor in
                        await Task.yield(); if gen == inspectorLayoutGeneration { vis.applyRecordedLayout() }
                    }
                }
        }.background { ThemeBackdropBackground(backdrop: appState.preferences.themeBackdrop).ignoresSafeArea() }
        Group {
            if #available(macOS 27.0, *), shellOverride != .fixed {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    WorkspaceSidebar()
                        .navigationSplitViewColumnWidth(min: sidebarMinimumWidth, ideal: sidebarIdealWidth, max: 320)
                        .workspaceFrameProbe("sidebar")
                } detail: { docColumn }.onChange(of: appState.windowState.workspaceSearchUI.focusRequestID) { _, _ in
                    if columnVisibility == .detailOnly, appState.isWorkspaceSearchFocusKeyWindow(hostWindow.window) {
                        columnVisibility = .all
                    }
                }
            } else {
                let sidebarBG = NSViewBox(make: {
                    let vw = NSVisualEffectView(); vw.material = .sidebar; vw.blendingMode = .behindWindow
                    vw.state = .followsWindowActiveState; return vw
                }, update: { _ in })
                HStack(spacing: 0) {
                    WorkspaceSidebar().frame(width: 256).workspaceFrameProbe("sidebar")
                        .background(sidebarBG.ignoresSafeArea())
                    Divider(); docColumn
                }
            }
        }.navigationTitle(title).navigationSubtitle(subtitle).toolbar {
            ToolbarItem(placement: .primaryAction) {
                Picker("Layout", selection: appState.bind(\.layoutMode, appState.setLayoutMode)) {
                    Label("Source", systemImage: "doc.plaintext").tag(EditorLayoutMode.sourceOnly)
                    Label("Source and Preview", systemImage: "rectangle.split.2x1").tag(EditorLayoutMode.sourcePreview)
                    if appState.isExperimentalWYSIWYGAvailable {
                        Label("WYSIWYG (Experimental)", systemImage: "textformat").tag(EditorLayoutMode.wysiwyg)
                    }
                }.pickerStyle(.segmented).labelStyle(.iconOnly).disabled(!appState.hasOpenDocument)
                    .help("Choose editor layout (⌘⇧P cycles layouts)")
            }
            #if compiler(>=6.2)
                if #available(macOS 26.0, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
            #endif
            ToolbarItem(placement: .primaryAction) {
                Button { vis.toggle() } label: { Label("Inspector", systemImage: "sidebar.trailing") }
                    .disabled(!appState.hasOpenDocument).help(vis.isPresented ? "Hide Inspector" : "Show Inspector")
            }
        }.onChange(of: vis.userIntent) { _, intent in inspectorIntent = intent }
            .onChange(of: inspectorIntent) { _, intent in vis.setUserIntent(intent) }
            .onChange(of: hidden) { _, now in
                if let win = hostWindow.window { appState.setWorkspaceSidebarHidden(now, in: win) }
            }.alert(err?.title ?? "Error", isPresented: errOn) {
                if let show = err?.showWindow { Button("Show") { show(); appState.dismissError() } }
                Button("OK") { appState.dismissError() }
            } message: { Text(err?.message ?? "") }.background(meta).task {
                await Task.yield(); appState.restoreLastOpenedFileIfNeeded()
                #if DEBUG
                    appState.showExportHTMLFeedbackSmokeIfRequested()
                #endif
            }
    }

    private var emptyEditor: some View {
        let recents = Array(appState.registry.recentItemURLs.prefix(5))
        return ContentUnavailableView { Label("No Document", systemImage: "doc.text") } description: {
            Text("Open a Markdown or MDX file, or a folder of posts.")
        } actions: {
            VStack(spacing: 14) {
                Button("Open…") { appState.openFile() }.buttonStyle(.borderedProminent).controlSize(.large)
                if !recents.isEmpty {
                    VStack(spacing: 2) {
                        Text("Recent").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.bottom, 2)
                        ForEach(recents, id: \.self) { url in
                            Button { appState.openExternalFile(url) } label: {
                                Label(url.lastPathComponent, systemImage: url.hasDirectoryPath ? "folder" : "doc.text")
                            }.buttonStyle(.link).help(url.path(percentEncoded: false))
                        }
                    }
                }
            }
        }
    }
}

@MainActor private final class HostWindowReference { weak var window: NSWindow? }

@MainActor private final class WindowMetadataView: NSView {
    private var pendingURL: URL?, pendingEdited = false, onWindow: ((NSWindow) -> Void)?
    private weak var lastWin: NSWindow?
    private var lastURL: URL?, lastEdited: Bool?, applyTask: Task<Void, Never>?

    func update(url: URL?, edited: Bool, onWindow: @escaping (NSWindow) -> Void) {
        self.onWindow = onWindow; let dirty = pendingURL != url || pendingEdited != edited || lastWin !== window
            || lastURL != url || lastEdited != edited
        pendingURL = url; pendingEdited = edited; if dirty { scheduleApply() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow(); scheduleApply()
    }

    private func scheduleApply() {
        applyTask?.cancel()
        applyTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, let win = window else { return }; applyTask = nil
            if win.identifier != AppState.exportHTMLWorkspaceWindowIdentifier {
                win.identifier = AppState.exportHTMLWorkspaceWindowIdentifier
                NotificationCenter.default.post(name: AppState.exportHTMLWindowRegistered, object: win)
            }
            if lastWin !== win || lastURL != pendingURL { win.representedURL = pendingURL }
            if lastWin !== win || lastEdited != pendingEdited { win.isDocumentEdited = pendingEdited }
            let changed = lastWin !== win; lastWin = win; lastURL = pendingURL; lastEdited = pendingEdited
            if changed { onWindow?(win) }
        }
    }

    deinit { applyTask?.cancel() }
}
