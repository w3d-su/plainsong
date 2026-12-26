import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkspaceKit

struct WorkspaceFilesSidebar: View {
    @EnvironmentObject private var appState: AppState
    @State private var selectionDeferral = FilesSelectionDeferral()
    @State private var selectionRevertTick = 0
    @State private var creationRequest: CreationRequest?
    @State private var itemName = ""
    @State private var renameTarget: WorkspaceFileNode?
    @State private var renameName = ""
    @State private var isRootExpanded = true

    var body: some View {
        Group {
            // swiftlint:disable:next redundant_discardable_let
            let _ = selectionRevertTick
            if let tree = appState.workspaceTree {
                List(selection: selectionBinding) {
                    DisclosureGroup(isExpanded: $isRootExpanded) {
                        ForEach(tree.root.children) { node in
                            WorkspaceTreeNodeRow.row(
                                node: node,
                                rootURL: appState.workspaceRootURL,
                                expandedNodeIDs: tree.expandedNodeIDs,
                                actions: rowActions
                            )
                        }
                    } label: { rootLabel }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .safeAreaInset(edge: .bottom, spacing: 0) { bottomControls }
            } else {
                ContentUnavailableView {
                    Label("No Folder Open", systemImage: "folder")
                } description: {
                    Text("Open a folder to browse and edit its Markdown and MDX files.")
                } actions: {
                    Button("Open…") { appState.openFile() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .alert(creationRequest?.kind.title ?? "New Item", isPresented: createAlertIsPresented) {
            TextField("Name", text: $itemName)
            Button("Create") {
                if let creationRequest { create(creationRequest) }
                creationRequest = nil
            }
            Button("Cancel", role: .cancel) { creationRequest = nil }
        } message: { Text(creationRequest?.kind.prompt ?? "") }
        .alert("Rename “\(renameTarget?.name ?? "")”", isPresented: renameAlertIsPresented) {
            TextField("Name", text: $renameName)
            Button("Rename") {
                if let renameTarget { appState.renameWorkspaceItem(id: renameTarget.id, to: renameName) }
                renameTarget = nil
            }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        }
        .onDisappear { selectionDeferral.cancelPendingOpen() }
        .onChange(of: appState.windowState.workspaceTreeRevealRequest) { isRootExpanded = true }
    }

    private var rootLabel: some View {
        Label {
            Text(appState.workspaceRootURL?.lastPathComponent ?? "Workspace").fontWeight(.semibold).lineLimit(1)
        } icon: {
            Image(systemName: "folder.fill").foregroundStyle(.tint)
        }
        .selectionDisabled()
        .help(appState.workspaceRootURL?.path(percentEncoded: false) ?? "")
        .contextMenu {
            Button("New File") { beginCreation(.file, inDirectoryID: nil) }
            Button("New Folder") { beginCreation(.folder, inDirectoryID: nil) }
            if let rootURL = appState.workspaceRootURL {
                Divider()
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([rootURL]) }
            }
        }
    }

    private var bottomControls: some View {
        HStack {
            Menu {
                Button("New File") { beginCreation(.file, inDirectoryID: selectedDirectoryID) }
                Button("New Folder") { beginCreation(.folder, inDirectoryID: selectedDirectoryID) }
            } label: {
                Label("Add", systemImage: "plus").labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .frame(width: 30, height: 30)
            .plainsongGlass(in: Circle())
            .help("Add a file or folder")

            Spacer()

            Menu {
                Picker("Show", selection: Binding(
                    get: { appState.windowState.showAllFiles },
                    set: { if $0 != appState.windowState.showAllFiles { appState.toggleShowAllFiles() } }
                )) {
                    Text("Markdown Files Only").tag(false)
                    Text("All Files").tag(true)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                Label("Filter", systemImage: "line.3.horizontal.decrease").labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .frame(width: 30, height: 30)
            .plainsongGlass(in: Circle())
            .help(appState.windowState.showAllFiles ? "Showing all files" : "Showing Markdown files only")
            .accessibilityValue(appState.windowState.showAllFiles ? "All Files" : "Markdown Files Only")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var selectionBinding: Binding<WorkspaceFileNode.ID?> {
        Binding(
            get: { selectionDeferral.pendingID ?? appState.workspaceTree?.selectedNodeID },
            set: { newValue in
                let isMouse = NSApp.currentEvent.map { [.leftMouseDown, .leftMouseUp].contains($0.type) } ?? false
                selectFile(id: newValue, requestingEditorFocus: isMouse)
            }
        )
    }

    private func selectFile(id nodeID: WorkspaceFileNode.ID?, requestingEditorFocus: Bool) {
        let current = selectionDeferral.pendingID ?? appState.workspaceTree?.selectedNodeID
        guard let nodeID else { return }
        let event = NSApp.currentEvent
        let window = event?.window ?? NSApp.keyWindow
        if nodeID == current {
            if requestingEditorFocus {
                selectionDeferral.reaffirmPendingMousePick(id: nodeID, window: window, event: event)
            }
            return
        }
        selectionDeferral.open(
            id: nodeID, requestingEditorFocus: requestingEditorFocus,
            pickWindow: window, pickEvent: event, appState: appState
        ) { selectionRevertTick += 1 }
    }

    private var rowActions: WorkspaceTreeRowActions {
        WorkspaceTreeRowActions(
            setExpanded: { [appState] in appState.setWorkspaceNodeExpanded($0, id: $1) },
            rename: { renameTarget = $0; renameName = $0.name },
            create: beginCreation(_:inDirectoryID:),
            fileClick: { selectFile(id: $0, requestingEditorFocus: true) },
            trash: { [appState] in appState.trashWorkspaceItem(id: $0) },
            move: { [appState] in appState.moveWorkspaceItem(id: $0, toDirectoryID: $1) }
        )
    }

    private var createAlertIsPresented: Binding<Bool> {
        Binding(get: { creationRequest != nil }, set: { if !$0 { creationRequest = nil } })
    }

    private var renameAlertIsPresented: Binding<Bool> {
        Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })
    }

    private var selectedDirectoryID: WorkspaceFileNode.ID? {
        guard let selected = appState.workspaceTree?.selectedNode, selected.isDirectory else { return nil }
        return selected.id
    }

    private func beginCreation(_ kind: WorkspaceSidebarCreationKind, inDirectoryID directoryID: WorkspaceFileNode.ID?) {
        itemName = kind.defaultName
        creationRequest = CreationRequest(kind: kind, directoryID: directoryID)
    }

    private func create(_ request: CreationRequest) {
        switch request.kind {
        case .file: appState.createWorkspaceFile(named: itemName, inDirectoryID: request.directoryID)
        case .folder: appState.createWorkspaceFolder(named: itemName, inDirectoryID: request.directoryID)
        }
    }

    private struct CreationRequest {
        let kind: WorkspaceSidebarCreationKind
        let directoryID: WorkspaceFileNode.ID?
    }
}

struct WorkspaceTreeRowActions {
    let setExpanded: (Bool, WorkspaceFileNode.ID) -> Void
    let rename: (WorkspaceFileNode) -> Void
    let create: (WorkspaceSidebarCreationKind, WorkspaceFileNode.ID?) -> Void
    let fileClick: (WorkspaceFileNode.ID) -> Void
    let trash: (WorkspaceFileNode.ID) -> Void
    let move: @MainActor @Sendable (WorkspaceFileNode.ID, WorkspaceFileNode.ID) -> Void
}

struct WorkspaceTreeNodeRow: View, Equatable {
    let node: WorkspaceFileNode
    let rootURL: URL?
    let expandedNodeIDs: Set<WorkspaceFileNode.ID>
    let actions: WorkspaceTreeRowActions

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.node == rhs.node, lhs.rootURL == rhs.rootURL else { return false }
        return lhs.node.isDirectory ? lhs.expandedNodeIDs == rhs.expandedNodeIDs : true
    }

    @ViewBuilder
    static func row(
        node: WorkspaceFileNode,
        rootURL: URL?,
        expandedNodeIDs: Set<WorkspaceFileNode.ID>,
        actions: WorkspaceTreeRowActions
    ) -> some View {
        let row = Self(node: node, rootURL: rootURL, expandedNodeIDs: expandedNodeIDs, actions: actions)
        if node.isDirectory { row } else { row.equatable() }
    }

    var body: some View {
        if node.isDirectory {
            DisclosureGroup(isExpanded: Binding(
                get: { expandedNodeIDs.contains(node.id) },
                set: { [actions, nodeID = node.id] in actions.setExpanded($0, nodeID) }
            )) {
                ForEach(node.children) { child in
                    Self.row(node: child, rootURL: rootURL, expandedNodeIDs: expandedNodeIDs, actions: actions)
                }
            } label: { rowLabel }
                .onDrop(of: [UTType.plainText.identifier], isTargeted: nil) { handleDrop($0) }
        } else {
            rowLabel
        }
    }

    private var rowLabel: some View {
        Label {
            Text(node.name).lineLimit(1).truncationMode(.middle)
        } icon: {
            Image(systemName: iconName)
        }
        .foregroundStyle(!node.isDirectory && !node.isEditableMarkdown ? .secondary : .primary)
        .tag(node.id)
        .selectionDisabled(!node.isEditableMarkdown)
        .onDrag { WorkspaceSidebarDragProvider.make(nodeID: node.id, imageURL: imageURL) }
        .simultaneousGesture(node.isEditableMarkdown ? TapGesture().onEnded { actions.fileClick(node.id) } : nil)
        .accessibilityIdentifier("plainsong.workspaceFiles.row.\(node.relativePath)")
        .help(node.relativePath)
        .contextMenu {
            if node.isDirectory {
                Button("New File") { actions.create(.file, node.id) }
                Button("New Folder") { actions.create(.folder, node.id) }
                Divider()
            }
            Button("Rename…") { actions.rename(node) }
            if let itemURL {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([itemURL]) }
            }
            Divider()
            Button("Move to Trash", role: .destructive) { actions.trash(node.id) }
        }
    }

    private var imageURL: URL? {
        if case .image = node.kind { return itemURL }
        return nil
    }

    private var itemURL: URL? {
        rootURL?.appending(path: node.relativePath, directoryHint: node.isDirectory ? .isDirectory : .notDirectory)
    }

    private var iconName: String {
        switch node.kind {
        case .directory: "folder"
        case .markdown, .mdx: "doc.text"
        case .image: "photo"
        case .other: "doc"
        }
    }

    func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard node.isDirectory,
              let provider = providers
                  .first(where: { $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) })
        else { return false }
        let move = actions.move
        let directoryID = node.id
        provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { @Sendable item, _ in
            let droppedID: String? = (item as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? (item as? String)
            guard let droppedID, droppedID != directoryID else { return }
            Task { @MainActor in move(droppedID, directoryID) }
        }
        return true
    }
}
