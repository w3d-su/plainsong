import AppKit
import MarkdownCore
import SwiftUI
import WorkspaceKit

struct DocumentJumpBar: View, Equatable {
    static let height: CGFloat = 30
    let rootURL: URL?, fileURL: URL?
    var relativePathInWorkspace: String?
    let fileKind: FileKind, isSaving: Bool
    let workspaceTree: () -> WorkspaceFileTree?, openNode: (WorkspaceFileNode.ID) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rootURL == rhs.rootURL && lhs.fileURL == rhs.fileURL
            && lhs.relativePathInWorkspace == rhs.relativePathInWorkspace
            && lhs.fileKind == rhs.fileKind && lhs.isSaving == rhs.isSaving
    }

    var body: some View {
        let segs: [FolderSegment] = {
            guard let fileURL else { return [] }; let parent = fileURL.deletingLastPathComponent()
            let names: [String]? = relativePathInWorkspace.map { $0.split(separator: "/").dropLast().map(String.init) }
                ?? JumpBarMenus.relativePath(of: parent, under: rootURL)
                .map { $0.split(separator: "/").map(String.init) }
            guard let rootURL, let names else {
                return [.init(id: parent.path(percentEncoded: false), name: parent.lastPathComponent,
                              url: parent, path: nil, root: false)]
            }
            return [.init(id: rootURL.path(percentEncoded: false), name: rootURL.lastPathComponent,
                          url: rootURL, path: [], root: true)] + names.indices.map { idx in
                let path = Array(names[...idx])
                let url = path.reduce(rootURL) { $0.appendingPathComponent($1, isDirectory: true) }
                return .init(id: url.path(percentEncoded: false), name: names[idx], url: url, path: path, root: false)
            }
        }()
        let fileName = fileURL?.lastPathComponent ?? "Untitled"
        HStack(spacing: 1) {
            ForEach(segs) { seg in
                HStack(spacing: 4) {
                    Image(systemName: seg.root ? "folder.fill" : "folder").imageScale(.small)
                        .foregroundStyle(seg.root ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    Text(seg.name).lineLimit(1).truncationMode(.middle)
                }.foregroundStyle(.secondary).accessibilityHidden(true).padding(.horizontal, 4).padding(.vertical, 2)
                    .overlay {
                        JumpBarMenuTarget(accessibilityLabel: seg.name, hasPrimaryMenu: seg.path != nil,
                                          primaryMenu: { folderMenu(path: seg.path) },
                                          contextMenu: { JumpBarMenus.copyMenu(for: seg.url, rootURL: rootURL) })
                    }.layoutPriority(seg.root ? 0.5 : 0)
                Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            HStack(spacing: 4) {
                Image(systemName: "doc.text").imageScale(.small).foregroundStyle(.secondary)
                Text(fileName).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    .accessibilityIdentifier("plainsong.editor.fileName")
                    .accessibilityLabel("Current editor file").accessibilityValue(fileName)
            }.padding(.horizontal, 4).padding(.vertical, 2).overlay {
                if let fileURL {
                    let parent = fileURL.deletingLastPathComponent().lastPathComponent
                    JumpBarMenuTarget(
                        accessibilityLabel: "Files in \(parent)", hasPrimaryMenu: segs.last?.path != nil,
                        primaryMenu: { folderMenu(path: segs.last?.path) },
                        contextMenu: { JumpBarMenus.copyMenu(for: fileURL, rootURL: rootURL) }
                    )
                }
            }.layoutPriority(1)
            Spacer(minLength: 8); if isSaving { ProgressView().controlSize(.mini).accessibilityLabel("Saving") }
            Text(fileKind.displayName).font(.caption.weight(.medium)).foregroundStyle(.secondary).fixedSize()
                .padding(.horizontal, 7).padding(.vertical, 2).background(.quaternary, in: Capsule())
        }.font(.callout).padding(.horizontal, 8).frame(height: Self.height)
            .help(fileURL?.path(percentEncoded: false) ?? "Untitled")
    }

    private func folderMenu(path: [String]?) -> NSMenu? {
        path.flatMap {
            let cur = relativePathInWorkspace ?? fileURL.flatMap { JumpBarMenus.relativePath(of: $0, under: rootURL) }
            return JumpBarMenus.folderMenu(path: $0, tree: workspaceTree(), currentRelativePath: cur, open: openNode)
        }
    }
}

private struct FolderSegment: Identifiable { let id: String, name: String, url: URL, path: [String]?, root: Bool }
extension FileKind { var displayName: String {
    self == .markdown ? "Markdown" : "MDX"
} }

struct JumpBarMenuTarget: NSViewRepresentable {
    let accessibilityLabel: String
    var hasPrimaryMenu = true
    let primaryMenu: () -> NSMenu?, contextMenu: () -> NSMenu

    func makeNSView(context: Context)
        -> TargetView
    {
        let vw = TargetView(); updateNSView(vw, context: context); return vw
    }

    func updateNSView(_ vw: TargetView, context _: Context) {
        vw.primaryMenu = primaryMenu; vw.contextMenuProvider = contextMenu; vw.setAccessibilityElement(true)
        vw.setAccessibilityRole(hasPrimaryMenu ? .popUpButton : .staticText); vw
            .setAccessibilityLabel(accessibilityLabel)
    }

    final class TargetView: NSView {
        var primaryMenu: (() -> NSMenu?)?, contextMenuProvider: (() -> NSMenu)?
        private var isHovered = false {
            didSet { needsDisplay = true }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas(); trackingAreas.forEach(removeTrackingArea)
            let opts: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect]
            addTrackingArea(NSTrackingArea(rect: .zero, options: opts, owner: self))
        }

        override func mouseEntered(with _: NSEvent) {
            isHovered = true
        }

        override func mouseExited(with _: NSEvent) {
            isHovered = false
        }

        override func draw(_: NSRect) {
            if isHovered { NSColor.quaternaryLabelColor.setFill(); NSBezierPath(roundedRect: bounds,
                                                                                xRadius: 5, yRadius: 5).fill() }
        }

        override func mouseDown(with event: NSEvent) {
            if let menu = primaryMenu?() { popUp(menu) } else { super.mouseDown(with: event) }
        }

        override func menu(for _: NSEvent) -> NSMenu? {
            contextMenuProvider?()
        }

        private func popUp(_ menu: NSMenu) {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: isFlipped ? bounds.maxY + 4 : -4),
                       in: self); isHovered = false
        }

        override func accessibilityPerformPress() -> Bool {
            guard let menu = primaryMenu?() else { return false }; popUp(menu); return true
        }

        override func accessibilityPerformShowMenu() -> Bool {
            guard let menu = contextMenuProvider?() else { return false }; popUp(menu); return true
        }
    }
}

@MainActor enum JumpBarMenus {
    static func folderMenu(
        path: [String], tree: WorkspaceFileTree?, currentRelativePath: String?,
        open: @escaping (WorkspaceFileNode.ID) -> Void
    ) -> NSMenu? {
        guard var node = tree?.root else { return nil }
        for name in path {
            guard let child = node.children.first(where: { $0.isDirectory && $0.name == name }) else { return nil }
            node = child
        }
        return WorkspaceFolderMenu(folder: node, currentRelativePath: currentRelativePath, open: open)
    }

    static func copyMenu(for url: URL, rootURL: URL?) -> NSMenu {
        let menu = NSMenu(), name = url.lastPathComponent
        let copy: (String) -> Void = {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString($0, forType: .string)
        }
        menu.addItem(ClosureMenuItem(title: "Copy “\(name)”") { copy(name) })
        menu.addItem(ClosureMenuItem(title: "Copy Path") { copy(url.path(percentEncoded: false)) })
        if let rel = relativePath(of: url, under: rootURL), !rel.isEmpty {
            menu.addItem(ClosureMenuItem(title: "Copy Relative Path") { copy(rel) })
        }
        menu.addItem(.separator()); menu.addItem(ClosureMenuItem(title: "Show in Finder") { revealInFinder(url) })
        return menu
    }

    static func relativePath(of url: URL, under rootURL: URL?) -> String? {
        guard let rootURL else { return nil }; let norm = WorkspaceRootContainment.normalizedDirectoryPath
        let cand = norm(url.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false))
        let root = norm(WorkspaceRootContainment.resolvedRootURL(rootURL).path(percentEncoded: false))
        return cand == root ? "" : try? WorkspaceRootContainment.relativePath(for: url, rootURL: rootURL)
    }
}

private final class WorkspaceFolderMenu: NSMenu, NSMenuDelegate {
    private let folder: WorkspaceFileNode, currentRelativePath: String?, open: (WorkspaceFileNode.ID) -> Void

    init(folder: WorkspaceFileNode, currentRelativePath: String?, open: @escaping (WorkspaceFileNode.ID) -> Void) {
        self.folder = folder; self.currentRelativePath = currentRelativePath; self.open = open
        super.init(title: folder.name); autoenablesItems = false; delegate = self
    }

    @available(*, unavailable) required init(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.items.isEmpty else { return }
        guard !folder.children.isEmpty else {
            let empty = NSMenuItem(title: "No Items", action: nil, keyEquivalent: ""); empty.isEnabled = false
            menu.addItem(empty); return
        }
        for child in folder.children {
            if child.isDirectory {
                let item = NSMenuItem(title: child.name, action: nil, keyEquivalent: "")
                item.submenu = WorkspaceFolderMenu(folder: child, currentRelativePath: currentRelativePath, open: open)
                menu.addItem(item)
            } else {
                let id = child.id, open = open, item = ClosureMenuItem(title: child.name) { open(id) }
                item.isEnabled = child.isEditableMarkdown
                item.state = child.relativePath == currentRelativePath ? .on : .off; menu.addItem(item)
            }
        }
    }
}

private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler; super.init(title: title, action: #selector(run), keyEquivalent: ""); target = self
    }

    @available(*, unavailable) required init(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func run() {
        handler()
    }
}
