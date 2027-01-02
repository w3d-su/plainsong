import AppKit
import MarkdownCore
import SwiftUI
import WorkspaceKit

/// Xcode-style jump bar: workspace › folders › document, with the file type trailing.
///
/// Like Xcode's, every segment is live: a folder lists its contents, the document lists its
/// siblings, and a right click copies the name or path (`JumpBarMenuTarget`). The document
/// segment keeps the `plainsong.editor.fileName` static text the UI tests use to find the
/// workspace window.
struct DocumentJumpBar: View, Equatable {
    /// The sidebar's navigator bar shares this row height so the two bottoms line up.
    static let height: CGFloat = 30

    let rootURL: URL?
    let fileURL: URL?
    var relativePathInWorkspace: String?
    let fileKind: FileKind
    let isSaving: Bool
    /// Read when a segment menu opens, never while laying out the bar.
    let workspaceTree: () -> WorkspaceFileTree?
    let openNode: (WorkspaceFileNode.ID) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rootURL == rhs.rootURL
            && lhs.fileURL == rhs.fileURL
            && lhs.relativePathInWorkspace == rhs.relativePathInWorkspace
            && lhs.fileKind == rhs.fileKind
            && lhs.isSaving == rhs.isSaving
    }

    var body: some View {
        let segments = folderSegments
        HStack(spacing: 1) {
            ForEach(segments) { segment in
                Label {
                    Text(segment.name).lineLimit(1).truncationMode(.middle)
                } icon: {
                    Image(systemName: segment.isRoot ? "folder.fill" : "folder")
                        .foregroundStyle(segment.isRoot ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                }
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .overlay {
                    JumpBarMenuTarget(
                        accessibilityLabel: segment.name,
                        hasPrimaryMenu: segment.treePath != nil,
                        primaryMenu: { folderMenu(path: segment.treePath) },
                        contextMenu: { JumpBarMenus.copyMenu(for: segment.url, rootURL: rootURL) }
                    )
                }
                .layoutPriority(segment.isRoot ? 0.5 : 0)

                Image(systemName: "chevron.compact.right")
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }

            Label {
                Text(fileName)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("plainsong.editor.fileName")
                    .accessibilityLabel("Current editor file")
                    .accessibilityValue(fileName)
            } icon: {
                Image(systemName: "doc.text").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .overlay {
                if let fileURL {
                    JumpBarMenuTarget(
                        accessibilityLabel: "Files in \(fileURL.deletingLastPathComponent().lastPathComponent)",
                        hasPrimaryMenu: segments.last?.treePath != nil,
                        primaryMenu: { folderMenu(path: segments.last?.treePath) },
                        contextMenu: { JumpBarMenus.copyMenu(for: fileURL, rootURL: rootURL) }
                    )
                }
            }
            .layoutPriority(1)

            Spacer(minLength: 8)
            if isSaving { ProgressView().controlSize(.mini).accessibilityLabel("Saving") }
            Text(fileKind.displayName)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize()
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(.quaternary, in: Capsule())
        }
        .font(.callout)
        .labelStyle(JumpBarLabelStyle())
        .padding(.horizontal, 8)
        .frame(height: Self.height)
        .help(fileURL?.path(percentEncoded: false) ?? "Untitled")
    }

    private var fileName: String {
        fileURL?.lastPathComponent ?? "Untitled"
    }

    private func folderMenu(path: [String]?) -> NSMenu? {
        guard let path else { return nil }
        return JumpBarMenus.folderMenu(
            path: path,
            tree: workspaceTree(),
            currentRelativePath: relativePathInWorkspace
                ?? fileURL.flatMap { JumpBarMenus.relativePath(of: $0, under: rootURL) },
            open: openNode
        )
    }

    /// The workspace root and the folders down to the document, or just the parent folder
    /// for a document outside a workspace.
    private var folderSegments: [FolderSegment] {
        guard let fileURL else { return [] }
        let parent = fileURL.deletingLastPathComponent()
        let folderNames: [String]? = if let relativePathInWorkspace {
            relativePathInWorkspace.split(separator: "/").dropLast().map(String.init)
        } else if let relativeFolder = JumpBarMenus.relativePath(of: parent, under: rootURL) {
            relativeFolder.split(separator: "/").map(String.init)
        } else {
            nil
        }
        guard let rootURL, let folderNames else {
            return [FolderSegment(name: parent.lastPathComponent, url: parent, treePath: nil, isRoot: false)]
        }
        var segments = [FolderSegment(name: rootURL.lastPathComponent, url: rootURL, treePath: [], isRoot: true)]
        for index in folderNames.indices {
            let path = Array(folderNames[...index])
            segments.append(FolderSegment(
                name: folderNames[index],
                url: path.reduce(rootURL) { $0.appendingPathComponent($1, isDirectory: true) },
                treePath: path,
                isRoot: false
            ))
        }
        return segments
    }
}

private struct FolderSegment: Identifiable {
    let name: String
    let url: URL
    /// Folder names below the workspace root, or `nil` outside a workspace.
    let treePath: [String]?
    let isRoot: Bool
    var id: String {
        url.path(percentEncoded: false)
    }
}

private struct JumpBarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

extension FileKind {
    var displayName: String {
        switch self {
        case .markdown: "Markdown"
        case .mdx: "MDX"
        }
    }
}

/// Click target laid over one jump bar segment, like Xcode's: left click pops the segment's
/// menu, right click its copy menu, and hovering draws the segment highlight.
///
/// Menus are AppKit menus built only when clicked, so a large workspace costs nothing when
/// the jump bar re-renders with the window. The target is its own accessibility pop-up button,
/// so the segment's text underneath keeps its identity (`plainsong.editor.fileName`).
struct JumpBarMenuTarget: NSViewRepresentable {
    let accessibilityLabel: String
    var hasPrimaryMenu = true
    let primaryMenu: () -> NSMenu?
    let contextMenu: () -> NSMenu

    func makeNSView(context _: Context) -> TargetView {
        let view = TargetView()
        update(view)
        return view
    }

    func updateNSView(_ view: TargetView, context _: Context) {
        update(view)
    }

    private func update(_ view: TargetView) {
        view.hasPrimaryMenu = hasPrimaryMenu
        view.primaryMenu = primaryMenu
        view.contextMenuProvider = contextMenu
        view.setAccessibilityLabel(accessibilityLabel)
    }

    final class TargetView: NSView {
        var hasPrimaryMenu = true
        var primaryMenu: (() -> NSMenu?)?
        var contextMenuProvider: (() -> NSMenu)?
        private var isHovered = false {
            didSet { needsDisplay = true }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self
            ))
        }

        override func mouseEntered(with _: NSEvent) {
            isHovered = true
        }

        override func mouseExited(with _: NSEvent) {
            isHovered = false
        }

        override func draw(_: NSRect) {
            guard isHovered else { return }
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        }

        override func mouseDown(with event: NSEvent) {
            guard let menu = primaryMenu?() else { return super.mouseDown(with: event) }
            popUp(menu)
        }

        override func menu(for _: NSEvent) -> NSMenu? {
            contextMenuProvider?()
        }

        private func popUp(_ menu: NSMenu) {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: isFlipped ? bounds.maxY + 4 : -4), in: self)
            isHovered = false
        }

        override func isAccessibilityElement() -> Bool {
            true
        }

        override func accessibilityRole() -> NSAccessibility.Role? {
            hasPrimaryMenu ? .popUpButton : .staticText
        }

        override func accessibilityPerformPress() -> Bool {
            guard let menu = primaryMenu?() else { return false }
            popUp(menu)
            return true
        }

        override func accessibilityPerformShowMenu() -> Bool {
            guard let menu = contextMenuProvider?() else { return false }
            popUp(menu)
            return true
        }
    }
}

/// The menus behind the jump bar segments.
@MainActor
enum JumpBarMenus {
    /// The workspace folder at `path` (folder names below the root), or `nil` outside a
    /// workspace or when the tree no longer has that folder.
    static func folderMenu(
        path: [String],
        tree: WorkspaceFileTree?,
        currentRelativePath: String?,
        open: @escaping (WorkspaceFileNode.ID) -> Void
    ) -> NSMenu? {
        guard var node = tree?.root else { return nil }
        for name in path {
            guard let child = node.children.first(where: { $0.isDirectory && $0.name == name }) else { return nil }
            node = child
        }
        return WorkspaceFolderMenu(folder: node, currentRelativePath: currentRelativePath, open: open)
    }

    /// Finder-style copy actions for a segment's file or folder.
    static func copyMenu(for url: URL, rootURL: URL?) -> NSMenu {
        let menu = NSMenu()
        let name = url.lastPathComponent
        menu.addItem(ClosureMenuItem(title: "Copy “\(name)”") { copy(name) })
        menu.addItem(ClosureMenuItem(title: "Copy Path") { copy(url.path(percentEncoded: false)) })
        if let relativePath = relativePath(of: url, under: rootURL), !relativePath.isEmpty {
            menu.addItem(ClosureMenuItem(title: "Copy Relative Path") { copy(relativePath) })
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        })
        return menu
    }

    /// `url`'s path below `rootURL`, joined with `/`, or `nil` when it is not inside it.
    /// Both sides are symlink-resolved (`WorkspaceRootContainment`) so a workspace opened
    /// through a symlinked root still matches session-canonical URLs. `url` equal to the
    /// root maps to `""`: `folderSegments` calls this on the parent folder, which can be
    /// the root itself, and `WorkspaceRootContainment.relativePath` throws there.
    static func relativePath(of url: URL, under rootURL: URL?) -> String? {
        guard let rootURL else { return nil }
        let resolvedCandidate = WorkspaceRootContainment.normalizedDirectoryPath(
            url.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        )
        let resolvedRoot = WorkspaceRootContainment.normalizedDirectoryPath(
            WorkspaceRootContainment.resolvedRootURL(rootURL).path(percentEncoded: false)
        )
        if resolvedCandidate == resolvedRoot { return "" }
        return try? WorkspaceRootContainment.relativePath(for: url, rootURL: rootURL)
    }

    private static func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
}

/// One workspace folder's contents. Subfolder menus fill in only when opened.
private final class WorkspaceFolderMenu: NSMenu, NSMenuDelegate {
    private let folder: WorkspaceFileNode
    private let currentRelativePath: String?
    private let open: (WorkspaceFileNode.ID) -> Void

    init(folder: WorkspaceFileNode, currentRelativePath: String?, open: @escaping (WorkspaceFileNode.ID) -> Void) {
        self.folder = folder
        self.currentRelativePath = currentRelativePath
        self.open = open
        super.init(title: folder.name)
        // Non-Markdown files are listed but disabled, as in the sidebar.
        autoenablesItems = false
        delegate = self
    }

    @available(*, unavailable)
    required init(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.items.isEmpty else { return }
        guard !folder.children.isEmpty else {
            let empty = NSMenuItem(title: "No Items", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        for child in folder.children {
            if child.isDirectory {
                let item = NSMenuItem(title: child.name, action: nil, keyEquivalent: "")
                item.submenu = WorkspaceFolderMenu(folder: child, currentRelativePath: currentRelativePath, open: open)
                menu.addItem(item)
            } else {
                let nodeID = child.id
                let open = open
                let item = ClosureMenuItem(title: child.name) { open(nodeID) }
                item.isEnabled = child.isEditableMarkdown
                item.state = child.relativePath == currentRelativePath ? .on : .off
                menu.addItem(item)
            }
        }
    }
}

/// A menu item that runs a closure. It targets itself; the menu retains it.
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(runHandler), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func runHandler() {
        handler()
    }
}
