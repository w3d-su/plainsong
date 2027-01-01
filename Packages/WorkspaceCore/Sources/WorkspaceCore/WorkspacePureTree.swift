import Foundation

/// One flat snapshot row. `sidecarIndex` is an opaque adapter slot.
///
/// Negative indexes belong to synthetic nodes such as the root. The pure tree
/// never interprets the slot as a filesystem identity.
public struct WorkspacePureEntry: Equatable, Sendable {
    public let relativePath: String
    public let kind: WorkspaceFileKind
    public let identity: String?
    public let contentModificationDate: Date?
    public let sidecarIndex: Int

    public init(
        relativePath: String,
        kind: WorkspaceFileKind,
        identity: String?,
        contentModificationDate: Date?,
        sidecarIndex: Int
    ) {
        self.relativePath = relativePath
        self.kind = kind
        self.identity = identity
        self.contentModificationDate = contentModificationDate
        self.sidecarIndex = sidecarIndex
    }

    public var preferredNodeID: String {
        WorkspaceDisplayNodeID.make(identity: identity, relativePath: relativePath)
    }
}

public struct WorkspacePureNode: Equatable, Sendable {
    public let id: String
    public let name: String
    public let relativePath: String
    public let kind: WorkspaceFileKind
    public let contentModificationDate: Date?
    public let sidecarIndex: Int
    public var children: [Self]

    public init(
        id: String,
        name: String,
        relativePath: String,
        kind: WorkspaceFileKind,
        contentModificationDate: Date?,
        sidecarIndex: Int,
        children: [Self] = []
    ) {
        self.id = id
        self.name = name
        self.relativePath = relativePath
        self.kind = kind
        self.contentModificationDate = contentModificationDate
        self.sidecarIndex = sidecarIndex
        self.children = children
    }
}

/// Filter, order, and expansion state for a flat snapshot. No filesystem I/O.
public struct WorkspacePureTree: Equatable, Sendable {
    public struct Options: Equatable, Sendable {
        public let showAllFiles: Bool
        public init(showAllFiles: Bool) {
            self.showAllFiles = showAllFiles
        }
    }

    public static let rootSidecarIndex = -1

    public private(set) var root: WorkspacePureNode
    public private(set) var expandedNodeIDs: Set<String>
    public private(set) var selectedNodeID: String?
    private let nodesByID: [String: WorkspacePureNode]

    public init(
        root: WorkspacePureNode,
        expandedNodeIDs: Set<String> = [],
        selectedNodeID: String? = nil
    ) {
        self.root = root
        self.expandedNodeIDs = expandedNodeIDs
        self.selectedNodeID = selectedNodeID
        var index: [String: WorkspacePureNode] = [:]
        Self.indexNodes(root, into: &index)
        nodesByID = index
    }

    private init(
        root: WorkspacePureNode,
        expandedNodeIDs: Set<String>,
        selectedNodeID: String?,
        nodesByID: [String: WorkspacePureNode]
    ) {
        self.root = root
        self.expandedNodeIDs = expandedNodeIDs
        self.selectedNodeID = selectedNodeID
        self.nodesByID = nodesByID
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.root == rhs.root
            && lhs.expandedNodeIDs == rhs.expandedNodeIDs
            && lhs.selectedNodeID == rhs.selectedNodeID
    }

    public static func reconcile(
        previousExpandedNodeIDs: Set<String>,
        previousSelectedNodeID: String?,
        entries: [WorkspacePureEntry],
        options: Options
    ) -> Self {
        let built = PureTreeBuilder(entries: entries, options: options).build()
        guard !previousExpandedNodeIDs.isEmpty || previousSelectedNodeID != nil else {
            return Self(root: built.root, expandedNodeIDs: [], selectedNodeID: nil, nodesByID: built.index)
        }
        return Self(
            root: built.root,
            expandedNodeIDs: previousExpandedNodeIDs.filter { built.index[$0] != nil },
            selectedNodeID: previousSelectedNodeID.flatMap { built.index[$0] != nil ? $0 : nil },
            nodesByID: built.index
        )
    }

    public mutating func setExpanded(_ isExpanded: Bool, for nodeID: String) {
        if isExpanded { expandedNodeIDs.insert(nodeID) } else { expandedNodeIDs.remove(nodeID) }
    }

    public func isExpanded(_ nodeID: String) -> Bool {
        expandedNodeIDs.contains(nodeID)
    }

    public mutating func selectNode(id nodeID: String?) {
        selectedNodeID = nodeID
    }

    public func node(id nodeID: String) -> WorkspacePureNode? {
        nodesByID[nodeID]
    }

    private static func indexNodes(_ node: WorkspacePureNode, into index: inout [String: WorkspacePureNode]) {
        if index[node.id] == nil { index[node.id] = node }
        for child in node.children {
            indexNodes(child, into: &index)
        }
    }
}

private struct PureTreeBuilder {
    private struct Child {
        let entry: WorkspacePureEntry
        let parentKey: WorkspacePathByteKey
        let normalizedKey: WorkspacePathByteKey
        let name: String
        let preferredID: String
        let sortKey: WorkspacePathOrder.SiblingKey
        let sortPriority: Int
    }

    let entries: [WorkspacePureEntry]
    let options: WorkspacePureTree.Options

    func build() -> (root: WorkspacePureNode, index: [String: WorkspacePureNode]) {
        let byParent = Dictionary(grouping: collectVisible(), by: \.parentKey)
        let rootKey = WorkspacePathByteKey("")
        var visited: Set<WorkspacePathByteKey> = [rootKey]
        var seenIDs: Set<String> = []
        var duplicateIDs: Set<String> = []
        collectReachableIDs(from: rootKey, byParent: byParent, visited: &visited, seen: &seenIDs, dupes: &duplicateIDs)

        var index = [String: WorkspacePureNode](minimumCapacity: seenIDs.count + 1)
        var buildVisited: Set<WorkspacePathByteKey> = [rootKey]
        let children = buildChildren(
            parentKey: rootKey, byParent: byParent, duplicateIDs: duplicateIDs, visited: &buildVisited, index: &index
        )
        let root = WorkspacePureNode(
            id: WorkspaceDisplayNodeID.root, name: "", relativePath: "", kind: .directory,
            contentModificationDate: nil, sidecarIndex: WorkspacePureTree.rootSidecarIndex, children: children
        )
        index[root.id] = root
        return (root, index)
    }

    private func collectVisible() -> [Child] {
        var neededDirs: Set<WorkspacePathByteKey> = []
        var deferredDirs: [WorkspacePureEntry] = []
        var visible: [Child] = []
        visible.reserveCapacity(entries.count)
        for entry in entries {
            guard WorkspaceRelativePath.rejection(for: entry.relativePath, allowingRedundantSeparators: true) == nil
            else { continue }
            if !options.showAllFiles, entry.kind == .directory {
                deferredDirs.append(entry)
                continue
            }
            guard options.showAllFiles || entry.kind.isVisibleByDefault, let child = makeChild(entry) else { continue }
            visible.append(child)
            if !options.showAllFiles, !child.parentKey.bytes.isEmpty {
                addAncestors(of: entry.relativePath, into: &neededDirs)
            }
        }
        guard !neededDirs.isEmpty else { return visible }
        for entry in deferredDirs {
            let parts = entry.relativePath.splitOnPathSeparator()
            let key = WorkspacePathByteKey(parts.joined(separator: "/"))
            guard neededDirs.contains(key), let child = makeChild(entry, parts: parts) else { continue }
            visible.append(child)
        }
        return visible
    }

    private func addAncestors(of path: String, into dirs: inout Set<WorkspacePathByteKey>) {
        let parts = path.splitOnPathSeparator()
        guard parts.count > 1 else { return }
        var prefix = parts.dropLast().joined(separator: "/")
        while !prefix.isEmpty, dirs.insert(WorkspacePathByteKey(prefix)).inserted {
            guard let sep = prefix.lastPathSeparatorIndex else { break }
            prefix = String(prefix[..<sep])
        }
    }

    private func makeChild(_ entry: WorkspacePureEntry, parts: [Substring]? = nil) -> Child? {
        let components = parts ?? entry.relativePath.splitOnPathSeparator()
        guard let leaf = components.last else { return nil }
        let parent = components.count > 1 ? components.dropLast().joined(separator: "/") : ""
        let name = String(leaf)
        let priority = if options.showAllFiles {
            0
        } else {
            switch entry.kind {
            case .markdown, .mdx: 0
            case .image: 1
            case .directory: 2
            case .other: 3
            }
        }
        return Child(
            entry: entry,
            parentKey: WorkspacePathByteKey(parent),
            normalizedKey: WorkspacePathByteKey(parent.isEmpty ? name : "\(parent)/\(name)"),
            name: name,
            preferredID: entry.preferredNodeID,
            sortKey: WorkspacePathOrder.SiblingKey(entry.relativePath, siblingName: name, parent: parent),
            sortPriority: priority
        )
    }

    private func collectReachableIDs(
        from parentKey: WorkspacePathByteKey,
        byParent: [WorkspacePathByteKey: [Child]],
        visited: inout Set<WorkspacePathByteKey>,
        seen: inout Set<String>,
        dupes: inout Set<String>
    ) {
        for child in byParent[parentKey] ?? [] {
            if !seen.insert(child.preferredID).inserted { dupes.insert(child.preferredID) }
            if child.entry.kind == .directory, visited.insert(child.normalizedKey).inserted {
                collectReachableIDs(
                    from: child.normalizedKey, byParent: byParent, visited: &visited, seen: &seen, dupes: &dupes
                )
            }
        }
    }

    private func buildChildren(
        parentKey: WorkspacePathByteKey,
        byParent: [WorkspacePathByteKey: [Child]],
        duplicateIDs: Set<String>,
        visited: inout Set<WorkspacePathByteKey>,
        index: inout [String: WorkspacePureNode]
    ) -> [WorkspacePureNode] {
        (byParent[parentKey] ?? []).sorted {
            $0.sortPriority != $1.sortPriority ? $0.sortPriority < $1.sortPriority : $0.sortKey.isBefore($1.sortKey)
        }.map { child in
            let nodeID = duplicateIDs.contains(child.preferredID)
                ? WorkspaceDisplayNodeID.disambiguated(child.preferredID, relativePath: child.entry.relativePath)
                : child.preferredID
            let nested = child.entry.kind == .directory && visited.insert(child.normalizedKey).inserted
                ? buildChildren(
                    parentKey: child.normalizedKey, byParent: byParent, duplicateIDs: duplicateIDs,
                    visited: &visited, index: &index
                )
                : []
            let node = WorkspacePureNode(
                id: nodeID, name: child.name, relativePath: child.entry.relativePath, kind: child.entry.kind,
                contentModificationDate: child.entry.contentModificationDate,
                sidecarIndex: child.entry.sidecarIndex, children: nested
            )
            if index[nodeID] == nil { index[nodeID] = node }
            return node
        }
    }
}
