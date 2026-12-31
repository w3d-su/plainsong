import MarkdownCore
import SwiftUI
import UIKit
import WorkspaceCore

extension IOSFileLocation {
    var parentDirectoryLocation: IOSFileLocation? {
        let bytes = Array(relativePath.utf8.reversed().drop { $0 == UInt8(ascii: "/") }.reversed())
        guard !bytes.isEmpty else { return nil }
        let par = bytes.lastIndex(of: UInt8(ascii: "/")).flatMap { String(bytes: bytes[..<$0], encoding: .utf8) } ?? ""
        return .init(workspaceID: workspaceID, accessGeneration: accessGeneration, relativePath: par,
                     fileURL: fileURL.deletingLastPathComponent(), resourceID: nil)
    }
}

struct IOSShellRootView: View {
    @ObservedObject var scene: IOSShellSceneState
    var recovery: IOSRecoveryController?
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let br = IOSWorkspaceBrowserView(scene: scene, recovery: recovery)
        let doc = IOSDocumentScreen(scene: scene, router: scene.actionRouter)
        Group {
            if sizeClass == .regular { NavigationSplitView { br } detail: { doc } } else {
                NavigationStack(path: $scene.navigationPath) { br.navigationDestination(for: IOSShellRoute.self) { _ in
                    doc
                } }
            }
        }.onAppear { scene.startObserving() }.onDisappear { scene.stopObserving() }
            .onChange(of: scene.chrome.hasDocument) { _, has in if !has { scene.navigationPath = [] } }
            .onChange(of: scenePhase) { _, ph in if ph == .background { scene.flushForBackground() } }
            .iosOKAlert(title: scene.presentedError?.title ?? "Error", message: scene.presentedError?.message,
                        isPresented: .isSome({ scene.presentedError }, { scene.presentedError = nil }),
                        onDismiss: { scene.presentedError = nil })
    }
}

struct IOSWorkspaceBrowserView: View {
    @ObservedObject var scene: IOSShellSceneState
    var recovery: IOSRecoveryController?

    var body: some View {
        let sc = scene
        Group {
            if sc.sceneWorkspaceEntries.isEmpty {
                let ws = sc.chrome.hasWorkspace
                ContentUnavailableView { Label(ws ? "Empty Workspace" : "No Workspace", systemImage: "folder") }
                    description: { Text(ws ? "No Markdown files were found here."
                            : "Open a Markdown file or a folder to browse its contents.") }
                    actions: {
                        Button("Open File or Folder") { sc.surfaces.openWorkspace?() }.buttonStyle(.borderedProminent)
                    }
            } else {
                List(sc.sceneWorkspaceEntries, children: \.kids, selection: $scene.selectedEntryID) { ent in
                    let avail = if case .available = ent.availability { true } else { false }
                    let ok = avail && ent.kind != .image && ent.kind != .other
                    let (icon, desc) = switch ent.kind {
                    case .directory: ("folder", "folder")
                    case .document(.mdx): ("doc.text", "MDX document")
                    case .document: ("doc.plaintext", "Markdown document")
                    case .image: ("photo", "image")
                    case .other: ("doc", "file")
                    }
                    let hint = switch ent.availability {
                    case let .available(cw): cw ? "Double-tap to open" : "Read only; double-tap to open"
                    case .downloading: "Downloading"
                    case .offline: "Offline"
                    case .unavailable: "Unavailable"
                    case .removed: "Removed"
                    }
                    let path = ent.location.relativePath, tr = path.hasSuffix("/") ? String(path.dropLast()) : path
                    let name = tr.split(separator: "/").last.map(String.init) ?? path
                    Label { Text(name).lineLimit(1) } icon: {
                        Image(systemName: icon).foregroundStyle(ent.kind == .directory ? Color.accentColor : .secondary)
                    }.opacity(avail ? 1 : 0.45).accessibilityLabel("\(name), \(desc)").accessibilityHint(hint)
                        .iosID("browser.entry.\(name)").frame(minHeight: 44).contentShape(Rectangle())
                        .onTapGesture { if !sc.selectDirectory(ent) { sc.openEntry(ent) } }.disabled(!ok)
                }.listStyle(.sidebar)
            }
        }.navigationTitle("Files").toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if let show = sc.surfaces.showRecentWorkspaces {
                    iosIconBtn("Recent Files and Folders", "clock", "browser.recents", action: show)
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let recovery { IOSRecoveryEntry(controller: recovery) }
                if let open = sc.surfaces.openWorkspace {
                    iosIconBtn("Open File or Folder", "folder.badge.plus", "browser.open", action: open)
                }
                iosIconBtn("New File", "doc.badge.plus", "browser.newFile") { sc.createDocument() }
                    .disabled(sc.newFileTarget == nil)
                if let ref = sc.surfaces.refreshWorkspace {
                    iosIconBtn("Refresh", "arrow.clockwise", "browser.refresh", action: ref)
                }
                IOSSettingsLink()
            }
        }
    }
}

private extension IOSWorkspaceEntry {
    var kids: [Self]? {
        children.isEmpty ? nil : children
    }
}

struct IOSDocumentScreen: View {
    @ObservedObject var scene: IOSShellSceneState
    @ObservedObject var router: IOSShellActionRouter
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let sc = scene
        VStack(spacing: 0) {
            if sc.chrome.hasDocument {
                IOSDocumentStatusChrome(chrome: sc.chrome)
                if let st = sc.exportStatus {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).accessibilityHidden(true); Text(st).font(.callout).iosWrap()
                    }.accessibilityElement(children: .combine).accessibilityLabel(st)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14)
                        .padding(.vertical, 8).background(.thinMaterial)
                }
                IOSDocumentStateBanner(chrome: sc.chrome, scene: sc)
                if case let .single(pane) = sc.layout {
                    Picker("View", selection: .ios({ pane }, { sc.showPane($0) })) {
                        Text("Source").tag(IOSEditorPane.source); Text("Preview").tag(IOSEditorPane.preview)
                    }.pickerStyle(.segmented).frame(maxWidth: 320).iosID("paneToggle")
                        .padding(.horizontal, 14).padding(.bottom, 8).frame(maxWidth: .infinity)
                }
                GeometryReader { px in
                    let reg = sizeClass == .regular
                    let sync: (CGFloat) -> Void = { sc.updateLayout(prefersRegularWidth: reg, contentWidth: $0) }
                    IOSEditorPreviewContainer(layout: sc.layout, editorView: sc.editorHostView,
                                              previewView: sc.previewHostView)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).onAppear { sync(px.size.width) }
                        .onChange(of: px.size.width) { _, wd in sync(wd) }
                        .onChange(of: sizeClass) { _, _ in sync(px.size.width) }
                }.background { IOSAuthoringShortcutHosts(scene: sc, router: router, group: .find) }
                if sc.layout != .single(.preview) { IOSAuthoringKeyboardBar(scene: sc, router: router) }
            } else {
                let msg = sc.chrome.hasWorkspace ? "Choose a file from the workspace."
                    : "Open a file or folder to begin."
                ContentUnavailableView("No File Open", systemImage: "doc.text.magnifyingglass", description: Text(msg))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.toolbar {
            if sc.chrome.hasDocument {
                IOSAuthoringToolbarItems(scene: sc, router: router)
                ToolbarItem(placement: .topBarLeading) { IOSSettingsLink() }
            }
        }.sheet(item: .onNil({ sc.presentation }, { sc.dismissPresentation() })) { pres in
            let view: AnyView? = sc.sheetContext.flatMap { ctx in
                switch pres {
                case .frontmatter: sc.surfaces.makeAuthoringPanel?(.frontmatter, ctx)
                case .findReplace: sc.surfaces.makeAuthoringPanel?(.findReplace, ctx)
                case .imagePicker: sc.surfaces.makeImagePicker?(ctx)
                case .workspaceSearch: AnyView(IOSWorkspaceSearchSheet(scene: sc, search: sc.workspaceSearch))
                }
            }
            if let view { view } else {
                let msg = "This panel needs a provider that isn't wired in yet."
                NavigationStack {
                    ContentUnavailableView("Not Available Yet", systemImage: "hammer", description: Text(msg))
                        .iosToolbarDone { sc.dismissPresentation() }
                }.presentationDetents([.medium, .large])
            }
        }.onChange(of: sc.layout) { _, lay in if lay == .single(.preview) { sc.editorHostView?.endEditing(true) } }
            .onAppear { sc.documentScreenDidAppear() }.onDisappear { sc.documentScreenDidDisappear() }
    }
}

private struct IOSDocumentStatusChrome: View {
    let chrome: IOSShellChromeSnapshot
    var body: some View {
        let ch = chrome, map: [IOSShellChromeSnapshot.Status: String] = [
            .noDocument: "No file", .opening: "Opening…", .ready: ch.isDirty ? "Edited" : "Saved",
            .conflict: "Conflict", .unavailable: "Unavailable", .closed: "Closed",
        ]
        let tag = { (txt: String) in
            Text(txt).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .padding(.horizontal, 8).padding(.vertical, 4).background(.quaternary, in: Capsule())
        }
        HStack(spacing: 8) {
            Image(systemName: "doc.text").foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    let lbl = "Current file, \(ch.documentTitle)\(ch.isDirty ? ", edited" : "")"
                    Text(ch.documentTitle).font(.headline).lineLimit(1).minimumScaleFactor(0.75)
                        .iosID("editor.fileName").accessibilityLabel(lbl).accessibilityAddTraits(.isHeader)
                    if ch.isDirty { Circle().fill(.orange).frame(width: 8, height: 8).accessibilityHidden(true) }
                }
                Text(map[ch.status] ?? "").iosMuted().lineLimit(1).minimumScaleFactor(0.8)
                if let st = ch.statistics {
                    let lbl = "\(st.lineCount) lines, \(st.wordCount) words, \(st.characterCount) characters"
                    Text("\(st.lineCount) lines · \(st.wordCount) words · \(st.characterCount) characters")
                        .iosMuted().monospacedDigit().lineLimit(2).minimumScaleFactor(0.85)
                        .accessibilityLabel(lbl).iosID("editor.statistics")
                } else if ch.status == .ready { Text("Counting…").iosMuted() }
            }
            Spacer(minLength: 8)
            if !ch.editorCanWrite, ch.status == .ready { tag("Read Only") }
            if let kind = ch.documentKind { tag(kind == .mdx ? "MDX" : "Markdown") }
            if ch.isSaving { ProgressView().controlSize(.small).accessibilityLabel("Saving") }
        }.padding(.horizontal, 14).padding(.vertical, 10).background(.bar)
    }
}

private struct IOSDocumentStateBanner: View {
    let chrome: IOSShellChromeSnapshot, scene: IOSShellSceneState
    @State private var reviewingVersions: IOSCloudVersionRequest?

    var body: some View {
        let sc = scene, ch = chrome
        let saveHint = "Save the retained text to a different folder without closing this document"
        Group {
            switch ch.status {
            case .opening: banner(.blue, nil, "Opening document…", nil, false) { EmptyView() }
            case .conflict:
                banner(.orange, "exclamationmark.triangle", "File changed outside this editor", ch.statusDetail) {
                    adaptive {
                        btn("Reload", "Replace editor contents with the file on disk") { sc.resolveExternal(.reload) }
                        if let copy = sc.surfaces.resolveConflictCopy { btn("Save a Copy", action: copy) }
                    }
                }
            case .unavailable:
                banner(.red, "exclamationmark.octagon", "Document unavailable", ch.statusDetail) {
                    if ch.hasCloudVersionConflict, let id = ch.documentIdentity,
                       sc.surfaces.reviewCloudVersions != nil, sc.surfaces.applyCloudVersion != nil
                    { btn("Review iCloud Versions") { reviewingVersions = .init(documentID: id) } }
                    adaptive {
                        if sc.surfaces.reselectUnavailableWorkspace != nil {
                            btn("Choose File or Folder Again") { sc.reselectUnavailableDocument() }
                                .iosID("document.choose-again")
                        }
                        if let copy = sc.surfaces.resolveConflictCopy { btn("Save a Copy", saveHint, action: copy) }
                    }
                }
            case .ready, .noDocument, .closed: EmptyView()
            }
        }.sheet(item: $reviewingVersions, onDismiss: sc.surfaces.cloudVersionReviewEnded) { req in
            if let load = sc.surfaces.reviewCloudVersions, let apply = sc.surfaces.applyCloudVersion {
                IOSCloudVersionPicker(documentID: req.documentID, load: load, apply: apply)
                    .onDisappear { sc.surfaces.cloudVersionReviewEnded?() }
            }
        }
    }

    private func adaptive(@ViewBuilder content: () -> some View) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { content() }; VStack(alignment: .leading, spacing: 8) { content() }
        }
    }

    private func banner(_ tint: Color, _ icon: String?, _ title: String, _ detail: String?,
                        _ showActions: Bool = true, @ViewBuilder actions: () -> some View) -> some View
    {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if let icon { Image(systemName: icon).foregroundStyle(tint).accessibilityHidden(true) } else {
                    ProgressView().controlSize(.small).accessibilityLabel("Opening")
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(icon == nil ? .callout : .callout.weight(.medium)).iosWrap()
                    if let detail { Text(detail).iosMuted().iosWrap() }
                }; Spacer(minLength: 0)
            }
            if showActions { actions() }
        }.padding(.horizontal, 14).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
            .background(tint.opacity(0.16)).accessibilityElement(children: .contain)
    }

    private func btn(_ title: String, _ hint: String = "", action: @escaping () -> Void) -> some View {
        iosBtn(title, action).fixedSize(horizontal: true, vertical: false).accessibilityHint(hint)
    }
}

final class IOSDualPaneContainerView: UIView {
    enum Mode: Equatable { case single(IOSEditorPane), sideBySide }
    private(set) var mode: Mode = .single(.source), editorView: UIView?, previewView: UIView?
    private let separator = UIView(); var editorFraction: CGFloat = 0.5

    override init(frame: CGRect) {
        super.init(frame: frame); separator.backgroundColor = .separator; separator
            .isHidden = true; addSubview(separator)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        nil
    }

    func setPanes(editor: UIView?, preview: UIView?) {
        for (slot, next) in [(\IOSDualPaneContainerView.editorView, editor), (\.previewView, preview)]
            where self[keyPath: slot] !== next
        {
            self[keyPath: slot]?.removeFromSuperview(); self[keyPath: slot] = next
            if let next { insertSubview(next, belowSubview: separator) }
        }
        updateVisibility(); setNeedsLayout()
    }

    func apply(mode: Mode) {
        guard self.mode != mode else { return }; self.mode = mode; updateVisibility(); setNeedsLayout()
    }

    private func updateVisibility() {
        switch mode {
        case let .single(pn):
            editorView?.isHidden = pn != .source; previewView?.isHidden = pn != .preview; separator.isHidden = true
        case .sideBySide:
            editorView?.isHidden = false; previewView?.isHidden = false
            separator.isHidden = editorView == nil || previewView == nil
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        switch mode {
        case let .single(pane): (pane == .source ? editorView : previewView)?.frame = bounds; separator.frame = .zero
        case .sideBySide:
            let div = 1.0 / max(traitCollection.displayScale, 1), edW = (bounds.width - div) * editorFraction
            editorView?.frame = CGRect(x: 0, y: 0, width: edW, height: bounds.height)
            previewView?.frame = CGRect(x: edW + div, y: 0, width: bounds.width - edW - div, height: bounds.height)
            separator.frame = CGRect(x: edW, y: 0, width: div, height: bounds.height)
        }
    }
}

struct IOSEditorPreviewContainer: UIViewRepresentable {
    let layout: IOSContentLayout, editorView: UIView?, previewView: UIView?
    func makeUIView(context: Context) -> IOSDualPaneContainerView {
        let vw = IOSDualPaneContainerView(); updateUIView(vw, context: context); return vw
    }

    func updateUIView(_ box: IOSDualPaneContainerView, context _: Context) {
        box.setPanes(editor: editorView, preview: previewView)
        if case let .single(pane) = layout { box.apply(mode: .single(pane)) } else { box.apply(mode: .sideBySide) }
    }
}
