import SwiftUI
import WorkspaceCore

extension [IOSWorkspaceEntry] {
    func depthFirstFirst(_ predicate: (IOSWorkspaceEntry) -> Bool) -> IOSWorkspaceEntry? {
        for entry in self {
            if predicate(entry) { return entry }
            if let match = entry.children.depthFirstFirst(predicate) { return match }
        }
        return nil
    }
}

/// Parent-directory location for a workspace-relative file location. The root
/// directory is reached as `relativePath == ""` — the parent of any top-level
/// entry. Preserves the location's byte spelling (contracts.md §4).
extension IOSFileLocation {
    var parentDirectoryLocation: IOSFileLocation? {
        guard !relativePath.isEmpty else { return nil }
        var bytes = Array(relativePath.utf8)
        while bytes.last == UInt8(ascii: "/") {
            bytes.removeLast()
        }
        guard !bytes.isEmpty else { return nil }
        let parentPath = bytes.lastIndex(of: UInt8(ascii: "/"))
            .flatMap { String(bytes: bytes[..<$0], encoding: .utf8) } ?? ""
        return IOSFileLocation(
            workspaceID: workspaceID, accessGeneration: accessGeneration,
            relativePath: parentPath, fileURL: fileURL.deletingLastPathComponent(), resourceID: nil
        )
    }
}

/// Scene root. Compact width: `NavigationStack` with the file browser as root
/// and the document pushed on top (file navigation + source/preview toggle).
/// Regular width: `NavigationSplitView` sidebar + persistent detail, where the
/// document area still decides single-pane vs side-by-side from its *actual*
/// width — Split View and Stage Manager can shrink the detail below 900 pt.
///
/// All state lives in the per-scene `IOSShellSceneState`; this view only
/// forwards lifecycle (observe, background flush) and compact navigation.
struct IOSShellRootView: View {
    @ObservedObject var scene: IOSShellSceneState
    let recovery: IOSRecoveryController?

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase

    init(scene: IOSShellSceneState, recovery: IOSRecoveryController? = nil) {
        self.recovery = recovery
        _scene = ObservedObject(wrappedValue: scene)
    }

    var body: some View {
        Group {
            if horizontalSizeClass == .regular {
                NavigationSplitView {
                    IOSWorkspaceBrowserView(scene: scene, recovery: recovery)
                } detail: {
                    IOSDocumentScreen(scene: scene, router: scene.actionRouter)
                }
            } else {
                NavigationStack(path: $scene.navigationPath) {
                    IOSWorkspaceBrowserView(scene: scene, recovery: recovery)
                        .navigationDestination(for: IOSShellRoute.self) { route in
                            switch route {
                            case .document: IOSDocumentScreen(scene: scene, router: scene.actionRouter)
                            }
                        }
                }
            }
        }
        .onAppear { scene.startObserving() }
        .onDisappear { scene.stopObserving() }
        .onChange(of: scene.chrome.hasDocument) { _, hasDocument in if !hasDocument { scene.navigationPath = [] } }
        .onChange(of: scenePhase) { _, phase in if phase == .background { scene.flushForBackground() } }
        .alert(
            scene.presentedError?.title ?? "Error",
            isPresented: Binding(get: { scene.presentedError != nil }, set: { if !$0 { scene.dismissError() } }),
            presenting: scene.presentedError
        ) { _ in
            Button("OK", role: .cancel) { scene.dismissError() }
        } message: { Text($0.message) }
    }
}

/// File navigation for both size classes: the compact stack's root and the
/// regular split view's sidebar. Lists the facade's workspace entries —
/// tapping a document delegates to `facade.openSelectedURL` via the scene
/// state; the shell never reads or mutates files itself.
struct IOSWorkspaceBrowserView: View {
    @ObservedObject var scene: IOSShellSceneState
    var recovery: IOSRecoveryController?

    var body: some View {
        Group {
            if scene.sceneWorkspaceEntries.isEmpty {
                ContentUnavailableView {
                    Label(scene.chrome.hasWorkspace ? "Empty Workspace" : "No Workspace", systemImage: "folder")
                } description: {
                    Text(scene.chrome.hasWorkspace
                        ? "No Markdown files were found here."
                        : "Open a Markdown file or a folder to browse its contents.")
                } actions: {
                    Button("Open File or Folder") { scene.surfaces.openWorkspace?() }.buttonStyle(.borderedProminent)
                }
            } else {
                let entries = scene.sceneWorkspaceEntries
                List(entries, children: \.outlineChildren, selection: $scene.selectedEntryID) { entry in
                    IOSWorkspaceEntryRow(entry: entry)
                        .contentShape(Rectangle())
                        .onTapGesture { if !scene.selectDirectory(entry) { scene.openEntry(entry) } }
                        .disabled(!isTappable(entry))
                }
                .listStyle(.sidebar)
            }
        }
        .navigationTitle("Files")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if let showRecents = scene.surfaces.showRecentWorkspaces {
                    Button(action: showRecents) { Label("Recent Files and Folders", systemImage: "clock") }
                        .accessibilityIdentifier("plainsong.ios.browser.recents")
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let recovery { IOSRecoveryEntry(controller: recovery) }
                if let openWorkspace = scene.surfaces.openWorkspace {
                    Button(action: openWorkspace) { Label("Open File or Folder", systemImage: "folder.badge.plus") }
                        .accessibilityIdentifier("plainsong.ios.browser.open")
                }
                Button { scene.createDocument() } label: { Label("New File", systemImage: "doc.badge.plus") }
                    .disabled(scene.newFileTarget == nil).accessibilityIdentifier("plainsong.ios.browser.newFile")
                if let refresh = scene.surfaces.refreshWorkspace {
                    Button(action: refresh) { Label("Refresh", systemImage: "arrow.clockwise") }
                        .accessibilityIdentifier("plainsong.ios.browser.refresh")
                }
                IOSSettingsLink()
            }
        }
    }

    private func isTappable(_ entry: IOSWorkspaceEntry) -> Bool {
        guard case .available = entry.availability else { return false }
        switch entry.kind {
        case .document, .directory: return true
        default: return false
        }
    }
}

private struct IOSWorkspaceEntryRow: View {
    let entry: IOSWorkspaceEntry

    var body: some View {
        Label { Text(name).lineLimit(1) } icon: {
            Image(systemName: iconName).foregroundStyle(entry.kind == .directory ? Color.accentColor : Color.secondary)
        }
        .opacity(isAvailable ? 1 : 0.45)
        .accessibilityLabel("\(name), \(kindDescription)")
        .accessibilityHint(accessibilityHint)
        .accessibilityIdentifier("plainsong.ios.browser.entry.\(name)")
        .frame(minHeight: 44)
    }

    private var name: String {
        let path = entry.location.relativePath
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return trimmed.split(separator: "/").last.map(String.init) ?? trimmed
    }

    private var isAvailable: Bool {
        if case .available = entry.availability { return true }
        return false
    }

    private var iconName: String {
        switch entry.kind {
        case .directory: "folder"
        case let .document(kind): kind == .mdx ? "doc.text" : "doc.plaintext"
        case .image: "photo"
        case .other: "doc"
        }
    }

    private var kindDescription: String {
        switch entry.kind {
        case .directory: "folder"
        case let .document(kind): kind == .mdx ? "MDX document" : "Markdown document"
        case .image: "image"
        case .other: "file"
        }
    }

    private var accessibilityHint: String {
        switch entry.availability {
        case let .available(canWrite): canWrite ? "Double-tap to open" : "Read only; double-tap to open"
        case .downloading: "Downloading"
        case .offline: "Offline"
        case .unavailable: "Unavailable"
        case .removed: "Removed"
        }
    }
}

private extension IOSWorkspaceEntry {
    /// `List(children:)` needs an optional key path; empty directories collapse.
    var outlineChildren: [IOSWorkspaceEntry]? {
        children.isEmpty ? nil : children
    }
}
