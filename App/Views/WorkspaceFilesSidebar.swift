import AppKit
import Foundation
import MarkdownCore
import SwiftUI
import UniformTypeIdentifiers
import WorkspaceKit

struct WorkspaceFilesSidebar: View {
    @EnvironmentObject private var appState: AppState
    @State private var selectionDeferral = FilesSelectionDeferral()
    @State private var selectionRevertTick = 0
    @State private var creationRequest: (isFile: Bool, dirID: WorkspaceFileNode.ID?)?
    @State private var itemName = ""
    @State private var renameTarget: WorkspaceFileNode?
    @State private var renameName = ""
    @State private var isRootExpanded = true

    var body: some View {
        let isFile = creationRequest?.isFile == true
        let createOpen = Binding(get: { creationRequest != nil }, set: { if !$0 { creationRequest = nil } })
        let renameOpen = Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })
        let showAll = appState.windowState.showAllFiles
        let showBind = Binding(get: { appState.windowState.showAllFiles },
                               set: { if $0 != appState.windowState.showAllFiles { appState.toggleShowAllFiles() } })
        Group {
            // swiftlint:disable:next redundant_discardable_let
            let _ = selectionRevertTick
            if let tree = appState.workspaceTree {
                let sel = Binding<WorkspaceFileNode.ID?>(
                    get: { selectionDeferral.pendingID ?? appState.workspaceTree?.selectedNodeID }, set: { val in
                        let mouse = NSApp.currentEvent.map { [.leftMouseDown, .leftMouseUp].contains($0.type) } ?? false
                        selectFile(id: val, requestingEditorFocus: mouse)
                    }
                )
                let acts = WorkspaceTreeRowActions(
                    setExpanded: { [appState] in appState.setWorkspaceNodeExpanded($0, id: $1) },
                    rename: { renameTarget = $0; renameName = $0.name },
                    create: { itemName = $0 ? "Untitled.md" : "New Folder"; creationRequest = ($0, $1) },
                    fileClick: { selectFile(id: $0, requestingEditorFocus: true) },
                    trash: { [appState] in appState.trashWorkspaceItem(id: $0) },
                    move: { [appState] in appState.moveWorkspaceItem(id: $0, toDirectoryID: $1) }
                )
                let dirID = tree.selectedNode.flatMap { $0.isDirectory ? $0.id : nil }
                let filterHelp = showAll ? "Showing all files" : "Showing Markdown files only"
                List(selection: sel) {
                    DisclosureGroup(isExpanded: $isRootExpanded) {
                        ForEach(tree.root.children) {
                            WorkspaceTreeNodeRow.row(
                                node: $0, rootURL: appState.workspaceRootURL, expandedNodeIDs: tree.expandedNodeIDs,
                                actions: acts
                            )
                        }
                    } label: {
                        Label {
                            Text(appState.workspaceRootURL?.lastPathComponent ?? "Workspace").fontWeight(.semibold)
                                .lineLimit(1)
                        } icon: { Image(systemName: "folder.fill").foregroundStyle(.tint) }
                            .selectionDisabled().help(appState.workspaceRootURL?.path(percentEncoded: false) ?? "")
                            .contextMenu {
                                Button("New File") { itemName = "Untitled.md"; creationRequest = (true, nil) }
                                Button("New Folder") { itemName = "New Folder"; creationRequest = (false, nil) }
                                if let url = appState.workspaceRootURL {
                                    Divider(); Button("Show in Finder") { revealInFinder(url) }
                                }
                            }
                    }
                }.listStyle(.sidebar).scrollContentBackground(.hidden).safeAreaInset(edge: .bottom, spacing: 0) {
                    HStack {
                        circleMenu("Add", icon: "plus", help: "Add a file or folder") {
                            Button("New File") { itemName = "Untitled.md"; creationRequest = (true, dirID) }
                            Button("New Folder") { itemName = "New Folder"; creationRequest = (false, dirID) }
                        }
                        Spacer()
                        circleMenu("Filter", icon: "line.3.horizontal.decrease", help: filterHelp) {
                            Picker("Show", selection: showBind) {
                                Text("Markdown Files Only").tag(false); Text("All Files").tag(true)
                            }.pickerStyle(.inline).labelsHidden()
                        }.accessibilityValue(showAll ? "All Files" : "Markdown Files Only")
                    }.padding(.horizontal, 10).padding(.vertical, 8)
                }
            } else {
                ContentUnavailableView { Label("No Folder Open", systemImage: "folder") } description: {
                    Text("Open a folder to browse and edit its Markdown and MDX files.")
                } actions: { Button("Open…") { appState.openFile() } }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.alert(creationRequest == nil ? "New Item" : isFile ? "New File" : "New Folder", isPresented: createOpen) {
            TextField("Name", text: $itemName)
            Button("Create") {
                if let req = creationRequest {
                    if req.isFile { appState.createWorkspaceFile(named: itemName, inDirectoryID: req.dirID) } else {
                        appState.createWorkspaceFolder(named: itemName, inDirectoryID: req.dirID)
                    }
                }
                creationRequest = nil
            }
            Button("Cancel", role: .cancel) { creationRequest = nil }
        } message: { Text(creationRequest == nil ? "" : "Enter a name for the new \(isFile ? "file" : "folder").") }
            .alert("Rename “\(renameTarget?.name ?? "")”", isPresented: renameOpen) {
                TextField("Name", text: $renameName)
                Button("Rename") {
                    if let tgt = renameTarget { appState.renameWorkspaceItem(id: tgt.id, to: renameName)
                    }; renameTarget = nil
                }
                Button("Cancel", role: .cancel) { renameTarget = nil }
            }.onDisappear { selectionDeferral.cancelPendingOpen() }
            .onChange(of: appState.windowState.workspaceTreeRevealRequest) { isRootExpanded = true }
    }

    private func circleMenu(
        _ title: String, icon: String, help: String, @ViewBuilder content: () -> some View
    ) -> some View {
        Menu(content: content) { Label(title, systemImage: icon).labelStyle(.iconOnly) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width: 30, height: 30)
            .plainsongGlass(in: Circle()).help(help)
    }

    private func selectFile(id nodeID: WorkspaceFileNode.ID?, requestingEditorFocus: Bool) {
        guard let nodeID else { return }
        let cur = selectionDeferral.pendingID ?? appState.workspaceTree?.selectedNodeID
        let ev = NSApp.currentEvent, win = ev?.window ?? NSApp.keyWindow
        if nodeID == cur {
            if requestingEditorFocus { selectionDeferral.reaffirmPendingMousePick(id: nodeID, window: win, event: ev) }
            return
        }
        selectionDeferral.open(
            id: nodeID, requestingEditorFocus: requestingEditorFocus, pickWindow: win, pickEvent: ev, appState: appState
        ) { selectionRevertTick += 1 }
    }
}

struct WorkspaceTreeRowActions {
    let setExpanded: (Bool, WorkspaceFileNode.ID) -> Void, rename: (WorkspaceFileNode) -> Void
    let create: (Bool, WorkspaceFileNode.ID?) -> Void, fileClick: (WorkspaceFileNode.ID) -> Void
    let trash: (WorkspaceFileNode.ID) -> Void
    let move: @MainActor @Sendable (WorkspaceFileNode.ID, WorkspaceFileNode.ID) -> Void
}

struct WorkspaceTreeNodeRow: View, Equatable {
    let node: WorkspaceFileNode, rootURL: URL?, expandedNodeIDs: Set<WorkspaceFileNode.ID>,
        actions: WorkspaceTreeRowActions

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.node == rhs.node && lhs.rootURL == rhs.rootURL
            && (!lhs.node.isDirectory || lhs.expandedNodeIDs == rhs.expandedNodeIDs)
    }

    @ViewBuilder static func row(
        node: WorkspaceFileNode, rootURL: URL?, expandedNodeIDs: Set<WorkspaceFileNode.ID>,
        actions: WorkspaceTreeRowActions
    ) -> some View {
        let row = Self(node: node, rootURL: rootURL, expandedNodeIDs: expandedNodeIDs, actions: actions)
        if node.isDirectory { row } else { row.equatable() }
    }

    var body: some View {
        let dirHint: URL.DirectoryHint = node.isDirectory ? .isDirectory : .notDirectory
        let itemURL = rootURL?.appending(path: node.relativePath, directoryHint: dirHint)
        let imageURL: URL? = if case .image = node.kind { itemURL } else { nil }
        let icon = switch node.kind {
        case .directory: "folder"
        case .markdown, .mdx: "doc.text"
        case .image: "photo"
        case .other: "doc"
        }
        let label = Label { Text(node.name).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: icon) }
            .foregroundStyle(!node.isDirectory && !node.isEditableMarkdown ? .secondary : .primary)
            .tag(node.id).selectionDisabled(!node.isEditableMarkdown)
            .onDrag { WorkspaceSidebarDragProvider.make(nodeID: node.id, imageURL: imageURL) }
            .simultaneousGesture(node.isEditableMarkdown ? TapGesture().onEnded { actions.fileClick(node.id) } : nil)
            .accessibilityIdentifier("plainsong.workspaceFiles.row.\(node.relativePath)").help(node.relativePath)
            .contextMenu {
                if node.isDirectory {
                    Button("New File") { actions.create(true, node.id) }
                    Button("New Folder") { actions.create(false, node.id) }; Divider()
                }
                Button("Rename…") { actions.rename(node) }
                if let itemURL { Button("Show in Finder") { revealInFinder(itemURL) } }
                Divider(); Button("Move to Trash", role: .destructive) { actions.trash(node.id) }
            }
        if node.isDirectory {
            let expBind = Binding(get: { expandedNodeIDs.contains(node.id) },
                                  set: { [actions, id = node.id] in actions.setExpanded($0, id) })
            DisclosureGroup(isExpanded: expBind) {
                ForEach(node.children) {
                    Self.row(node: $0, rootURL: rootURL, expandedNodeIDs: expandedNodeIDs, actions: actions)
                }
            } label: { label }.onDrop(of: [UTType.plainText.identifier], isTargeted: nil) { handleDrop($0) }
        } else { label }
    }

    func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let plain = UTType.plainText.identifier
        guard node.isDirectory, let prov = providers.first(where: { $0.hasItemConformingToTypeIdentifier(plain) })
        else { return false }
        let move = actions.move, dirID = node.id
        prov.loadItem(forTypeIdentifier: plain, options: nil) { @Sendable item, _ in
            let dropped = (item as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? (item as? String)
            if let dropped, dropped != dirID { Task { @MainActor in move(dropped, dirID) } }
        }
        return true
    }
}

@MainActor final class FilesSelectionDeferral {
    var pendingID: WorkspaceFileNode.ID?
    var issued = 0, applied = 0
    private var openTask: Task<Void, Never>?, requestsEditorFocus = false
    private weak var pickWindow: NSWindow?, pickResponder: NSResponder?, pickEvent: NSEvent?

    #if DEBUG
        weak static var latestDebugInstance: FilesSelectionDeferral?
        static var debugRetryAttemptLimit: Int?
        var beforeFileRead: (@Sendable () -> Void)?
        private(set) var openAttempts: [(id: WorkspaceFileNode.ID, landed: Bool)] = []
    #endif

    private struct PickCtx { let id: WorkspaceFileNode.ID, seq: Int, doc: DocumentSession, root: URL?, app: AppState }
    private struct Attempt { let landed: Bool, fresh: Bool, retry: Bool }
    private static let stop = Attempt(landed: false, fresh: false, retry: false)

    func open(
        id nodeID: WorkspaceFileNode.ID, requestingEditorFocus: Bool, pickWindow: NSWindow?,
        pickEvent: NSEvent? = nil, appState: AppState, onDroppedPick: @escaping @MainActor () -> Void
    ) {
        #if DEBUG
            Self.latestDebugInstance = self
        #endif
        openTask?.cancel(); issued += 1
        let ctx = PickCtx(id: nodeID, seq: issued, doc: appState.shownSession,
                          root: appState.workspaceRootURL, app: appState)
        pendingID = nodeID; self.pickWindow = pickWindow; pickResponder = pickWindow?.firstResponder
        self.pickEvent = pickEvent; requestsEditorFocus = requestingEditorFocus
        openTask = Task { @MainActor [weak self] in await self?.runOpenLoop(ctx, onDropped: onDroppedPick) }
    }

    private func runOpenLoop(_ ctx: PickCtx, onDropped: @escaping @MainActor () -> Void) async {
        guard !Task.isCancelled, ctx.seq == issued else { return }; applied = ctx.seq; var landed = false, limit = 200
        #if DEBUG
            limit = Self.debugRetryAttemptLimit ?? 200
        #endif
        for _ in 0 ..< limit {
            guard isCurrent(ctx) else { break }
            let gen = ctx.app.workspaceRootContext.workspaceGeneration, out = await attemptSelection(ctx, gen: gen)
            landed = out.landed; if landed || !out.retry { break }
            let pickable = ctx.app.workspaceTree?.node(id: ctx.id)?.isEditableMarkdown == true
            let rctx = ctx.app.workspaceRootContext
            let changed = gen != rctx.workspaceGeneration || rctx.workspaceInstalledCaptureGeneration != rctx
                .workspaceGeneration
            guard pickable, changed || out.fresh else { break }
            do { try await Task.sleep(nanoseconds: 25_000_000) } catch { break }
        }
        guard ctx.seq == issued, !Task.isCancelled else { return }; clear(); if !landed { onDropped() }
    }

    private func attemptSelection(_ ctx: PickCtx, gen: UInt64) async -> Attempt {
        do {
            var beforeRead: (@Sendable () -> Void)?
            #if DEBUG
                beforeRead = beforeFileRead
            #endif
            let prep = try await ctx.app.prepareWorkspaceNodeSelection(id: ctx.id, beforeRead: beforeRead)
            guard isCurrent(ctx) else { return Self.stop }
            var landed = false, fresh = false
            if let prep {
                let focusOK = pickWindow.map { $0.firstResponder === pickResponder } ?? true
                landed = try ctx.app.commitWorkspaceNodeSelection(prep,
                                                                  requestingEditorFocus: requestsEditorFocus && focusOK)
                fresh = !landed
            }
            #if DEBUG
                openAttempts.append((id: ctx.id, landed: landed))
            #endif
            return Attempt(landed: landed, fresh: fresh, retry: true)
        } catch is CancellationError { return Self.stop } catch {
            guard isCurrent(ctx) else { return Self.stop }
            let sameGen = gen == ctx.app.workspaceRootContext.workspaceGeneration
            if sameGen { ctx.app.present(error, title: "Could Not Open File") }
            #if DEBUG
                openAttempts.append((id: ctx.id, landed: false))
            #endif
            return Attempt(landed: false, fresh: false, retry: !sameGen)
        }
    }

    private func isCurrent(_ ctx: PickCtx) -> Bool {
        !Task.isCancelled && ctx.seq == issued && ctx.app.shownSession === ctx.doc && ctx.app.workspaceRootURL == ctx
            .root
    }

    func reaffirmPendingMousePick(id: WorkspaceFileNode.ID, window: NSWindow?, event: NSEvent?) {
        guard pendingID == id, requestsEditorFocus, pickWindow === window,
              let event, event === pickEvent, [.leftMouseDown, .leftMouseUp].contains(event.type) else { return }
        pickResponder = window?.firstResponder
    }

    func cancelPendingOpen() {
        openTask?.cancel(); issued += 1; clear()
    }

    private func clear() {
        openTask = nil; pendingID = nil; pickWindow = nil; pickResponder = nil; pickEvent = nil; requestsEditorFocus =
            false
    }
}
