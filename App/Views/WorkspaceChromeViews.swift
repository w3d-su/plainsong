import AppKit
import EditorKit
import MarkdownCore
import SwiftUI
import WorkspaceKit

@MainActor func revealInFinder(_ url: URL) {
    NSWorkspace.shared.activateFileViewerSelecting([url])
}

enum WorkspaceLayout {
    static let editorMinimum: CGFloat = 260, previewMinimum: CGFloat = 260
    static func contentMinimum(preview: Bool) -> CGFloat {
        editorMinimum + (preview ? 1 + previewMinimum : 0)
    }
}

extension ObservableObject {
    @MainActor func bind<V>(_ kp: KeyPath<Self, V>, _ set: @escaping @MainActor (V) -> Void) -> Binding<V> {
        Binding(get: { self[keyPath: kp] }, set: { set($0) })
    }
}

struct NSViewBox<V: NSView>: NSViewRepresentable {
    let make: () -> V, update: (V) -> Void
    func makeNSView(context _: Context) -> V {
        let vw = make(); update(vw); return vw
    }

    func updateNSView(_ vw: V, context _: Context) {
        update(vw)
    }
}

extension View {
    func columnRow() -> some View {
        frame(minWidth: 0, alignment: .leading)
    }

    func fillFrame(_ align: Alignment = .center) -> some View {
        frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: align)
    }

    @ViewBuilder func workspaceFrameProbe(_ name: String) -> some View {
        #if DEBUG
            background(NSViewBox(make: { ProbeNSView(name) }, update: { _ in }))
        #else
            self
        #endif
    }

    @ViewBuilder func plainsongGlass(tint: Color? = nil, in shape: some Shape) -> some View {
        #if compiler(>=6.2)
            if #available(macOS 26.0, *) { glassEffect(.regular.tint(tint), in: shape) } else {
                background { ZStack { shape.fill(.regularMaterial); if let tint { shape.fill(tint) } } }
            }
        #else
            background { ZStack { shape.fill(.regularMaterial); if let tint { shape.fill(tint) } } }
        #endif
    }
}

#if DEBUG
    private final class ProbeNSView: NSView {
        convenience init(_ name: String) {
            self.init(frame: .zero); identifier = .init("plainsong.layout.\(name)")
        }

        override func hitTest(_: NSPoint) -> NSView? {
            nil
        }
    }
#endif

struct ThemeBackdropBackground: View {
    let backdrop: EditorThemeBackdrop
    var body: some View {
        if case let .glass(theme, style) = backdrop {
            NSViewBox(make: { GlassBackdropView(theme: theme, style: style) }, update: { vw in
                if vw.theme != theme { vw.theme = theme }; if vw.style != style { vw.style = style }
            }).accessibilityHidden(true).allowsHitTesting(false)
        }
    }
}

struct WorkspaceStatusBar: View {
    @ObservedObject var session: DocumentSession
    var body: some View {
        HStack(spacing: 6) {
            Group {
                if let st = session.availableStatistics {
                    Text("\(st.lineCount) lines"); Text("·").foregroundStyle(.tertiary); Text("\(st.wordCount) words")
                    Text("·").foregroundStyle(.tertiary); Text("\(st.characterCount) characters")
                } else { Text("Counting…") }
            }.fixedSize(); Spacer()
        }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
            .padding(.horizontal, 12).frame(height: 24).accessibilityElement(children: .combine)
    }
}

struct WorkspaceSidebar: View {
    @EnvironmentObject private var appState: AppState
    @Namespace private var highlight

    var body: some View {
        let mode = appState.windowState.workspaceSearchUI.mode
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                modeBtn(.files, "Files", "folder", true, cur: mode)
                modeBtn(.search, "Search", "magnifyingglass", appState.canUseWorkspaceSearch, cur: mode)
            }.padding(2).plainsongGlass(in: Capsule()).animation(.snappy(duration: 0.25), value: mode)
                .frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .contain)
                .accessibilityLabel("Sidebar Mode").accessibilityIdentifier(WorkspaceSearchAccessibility.modePicker)
                .padding(.horizontal, 10).frame(height: DocumentJumpBar.height, alignment: .bottom).padding(.bottom, 6)
            Group { if mode == .files { WorkspaceFilesSidebar() } else { WorkspaceSearchSidebar() } }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func modeBtn(
        _ item: WorkspaceSidebarMode, _ title: String, _ icon: String, _ on: Bool, cur: WorkspaceSidebarMode
    ) -> some View {
        let sel = cur == item
        return Button { appState.selectWorkspaceSidebarMode(item) } label: {
            Image(systemName: icon).font(.system(size: 12, weight: .medium))
                .foregroundStyle(sel ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)).frame(width: 28, height: 20)
                .background {
                    if sel { Capsule().fill(.primary.opacity(0.16)).matchedGeometryEffect(id: "sel", in: highlight) }
                }.contentShape(Capsule())
        }.buttonStyle(.plain).disabled(!on)
            .help(on || item == .files ? title : "Open a folder workspace to use Search")
            .accessibilityLabel(title).accessibilityAddTraits(sel ? .isSelected : [])
    }
}

enum WorkspaceSidebarDragProvider {
    static func make(nodeID: String, imageURL: URL?) -> NSItemProvider {
        let prov = NSItemProvider(object: nodeID as NSString)
        if let imageURL { prov.registerObject(imageURL as NSURL, visibility: .all) }; return prov
    }
}

struct TagFlowLayout: Layout {
    var spacing: CGFloat = 4, lineSpacing: CGFloat = 4
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        run(subviews, maxW: proposal.width ?? .infinity)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        _ = run(subviews, maxW: bounds.width, origin: bounds.origin)
    }

    private func run(_ subviews: Subviews, maxW: CGFloat, origin: CGPoint? = nil) -> CGSize {
        var curX: CGFloat = 0, curY: CGFloat = 0, rowH: CGFloat = 0, maxRowW: CGFloat = 0
        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            if curX > 0, curX + spacing + sz.width > maxW { curY += rowH + lineSpacing; curX = 0; rowH = 0 }
            let xOff = curX > 0 ? curX + spacing : 0
            if let origin {
                let prop = ProposedViewSize(width: min(sz.width, maxW), height: sz.height)
                sub.place(at: CGPoint(x: origin.x + xOff, y: origin.y + curY), proposal: prop)
            }
            curX = min(xOff + sz.width, maxW); maxRowW = max(maxRowW, curX); rowH = max(rowH, sz.height)
        }
        return CGSize(width: maxRowW, height: curY + rowH)
    }
}

struct NoticeBar<Actions: View>: View {
    enum Tone { case neutral, caution, critical }
    let tone: Tone, systemImage: String, message: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        let tint: Color = tone == .neutral ? .secondary : tone == .caution ? .orange : .red
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: systemImage).symbolRenderingMode(.hierarchical).foregroundStyle(tint)
                .imageScale(.large).accessibilityHidden(true)
            Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) { actions() }.controlSize(.small).fixedSize()
        }.padding(.horizontal, 14).padding(.vertical, 9)
            .plainsongGlass(tint: tone == .neutral ? nil : tint.opacity(0.18), in: shape)
            .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 4).accessibilityElement(children: .contain)
    }
}

struct WorkspaceMutationRecoveryBanner: View {
    @EnvironmentObject private var appState: AppState
    var body: some View {
        let pr = appState.registry.workspaceMutationReconciliationPrompt
        let sec = switch pr?.secondaryAction {
        case .keepEditorCopy: "Keep Editor Copy"
        case .showEditorCopy: pr?.operation == .textRecovery ? "Show Recovery Copy" : "Show Editor Copy"
        case .stopTracking, nil: "Stop Tracking"
        }
        let reg = appState.registry
        let failPfx = reg.workspaceMutationOperationRecoveryLoadFailed && reg.workspaceMutationTextRecoveryLoadFailed
            ? "Workspace operation and editor-text recovery"
            : reg.workspaceMutationOperationRecoveryLoadFailed ? "Workspace operation recovery" : "Editor-text recovery"
        let msg: String = if appState.hasWorkspaceMutationRecoveryLoadFailure {
            "\(failPfx) could not be loaded. "
                + "File access is paused until the unreadable recovery is preserved separately."
        } else if let pr {
            switch pr.operation {
            case .creation: "The creation result for \(pr.sourceURL.lastPathComponent) is uncertain."
            case .relocation: "The final location of \(pr.sourceURL.lastPathComponent) is uncertain."
            case .trash: "The Trash result for \(pr.sourceURL.lastPathComponent) is uncertain."
            case .textRecovery:
                pr.secondaryAction == .stopTracking ? "The saved copy is safe, but recovery cleanup for "
                    + "\(pr.sourceURL.lastPathComponent) still needs attention."
                    : "A recovered editor copy of \(pr.sourceURL.lastPathComponent) is waiting."
            }
        } else { "Workspace item location must be reconciled." }
        NoticeBar(tone: .caution, systemImage: "exclamationmark.triangle.fill", message: msg) {
            if appState.hasWorkspaceMutationRecoveryLoadFailure {
                Button("Stop Tracking") { appState.stopTrackingWorkspaceMutationRecoveryLoadFailure() }
            } else {
                Button(sec) { appState.performWorkspaceMutationRecoverySecondaryAction() }
                if pr?.operation != .textRecovery {
                    Button("Check Again") { appState.reconcileCurrentWorkspaceMutationRecovery() }
                }
            }
        }
    }
}

struct ExportHTMLStatusBanner: View {
    @EnvironmentObject private var appState: AppState

    @MainActor static func announce(
        _ status: ExportHTMLStatus?, previous: ExportHTMLStatus?, post: (@MainActor (String) -> Void)? = nil
    ) {
        let msg: String
        switch status {
        case let .exporting(opID, name, prod):
            if case let .exporting(prevID, _, _) = previous, prevID == opID { return }
            msg = ExportHTMLAccessibility.progressLabel(fileName: name, product: prod)
        case let .notice(nt): guard status != previous else { return }; msg = nt.accessibilityLabel
        case nil: return
        }
        if let post { post(msg) } else {
            let info: [NSAccessibility.NotificationUserInfoKey: Any] = [
                .announcement: msg, .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
            NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: info)
        }
    }

    var body: some View {
        if let status = appState.windowState.exportHTMLStatus {
            let ax = ExportHTMLAccessibility.self
            HStack(alignment: .top, spacing: 10) {
                switch status {
                case let .exporting(_, name, prod):
                    ProgressView().controlSize(.small)
                    Text(prod == .print ? "Printing \(name)…" : "Exporting \(name)…")
                        .accessibilityLabel(ax.progressLabel(fileName: name, product: prod))
                        .accessibilityIdentifier(ax.progress)
                    Spacer(); Button("Cancel") { appState.cancelExportHTML() }.accessibilityIdentifier(ax.cancel)
                case let .notice(nt):
                    let ui = nt.severity.display; Image(systemName: ui.icon).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(ui.prefix): \(nt.title)").bold(); Text(nt.message).textSelection(.enabled)
                    }.accessibilityElement(children: .ignore).accessibilityLabel(nt.accessibilityLabel)
                        .accessibilityIdentifier(nt.accessibilityIdentifier)
                    Spacer()
                    if let url = nt.revealURL {
                        Button("Reveal in Finder") { revealInFinder(url) }.accessibilityIdentifier(ax.reveal)
                    }
                    Button("Dismiss") {
                        if case .notice = appState.windowState.exportHTMLStatus {
                            appState.windowState.exportHTMLStatus = nil
                        }
                    }.accessibilityIdentifier(ax.dismiss)
                }
            }.padding(10).background(Color(nsColor: .controlBackgroundColor))
        }
    }
}
