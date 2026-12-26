import Foundation
import WorkspaceCore

typealias WorkspacePathByteKey = WorkspaceCore.WorkspacePathByteKey
public typealias WorkspaceFileKind = WorkspaceCore.WorkspaceFileKind

public struct WorkspaceFileSnapshot: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public let relativePath: String
        public let kind: WorkspaceFileKind
        public let identity: String?
        public let contentModificationDate: Date?
        public let mutationExpectation: WorkspaceItemMutationExpectation?

        public init(
            relativePath: String,
            kind: WorkspaceFileKind,
            identity: String?,
            contentModificationDate: Date?,
            mutationExpectation: WorkspaceItemMutationExpectation? = nil
        ) {
            self.relativePath = Self.normalized(relativePath)
            self.kind = kind
            self.identity = identity
            self.contentModificationDate = contentModificationDate
            self.mutationExpectation = mutationExpectation
        }

        public var nodeID: WorkspaceFileNode.ID {
            WorkspaceDisplayNodeID.make(identity: identity, relativePath: relativePath)
        }

        private static func normalized(_ path: String) -> String {
            let components = path
                .splitOnPathSeparator(omittingEmptySubsequences: true)
                .joined(separator: "/")
            return path.hasLeadingPathSeparator ? "/\(components)" : components
        }
    }

    public let entries: [Entry]

    public init(entries: [Entry]) {
        self.entries = entries
    }
}

public struct WorkspaceFileNode: Identifiable, Sendable, Equatable {
    // swiftlint:disable:next type_name
    public typealias ID = String

    public let id: ID
    public let name: String
    public let relativePath: String
    public let kind: WorkspaceFileKind
    public let contentModificationDate: Date?
    public let mutationExpectation: WorkspaceItemMutationExpectation?
    public var children: [WorkspaceFileNode]

    public var isDirectory: Bool {
        kind == .directory
    }

    public var isEditableMarkdown: Bool {
        kind.isEditableMarkdown
    }

    public init(
        id: ID,
        name: String,
        relativePath: String,
        kind: WorkspaceFileKind,
        contentModificationDate: Date?,
        mutationExpectation: WorkspaceItemMutationExpectation? = nil,
        children: [WorkspaceFileNode] = []
    ) {
        self.id = id
        self.name = name
        self.relativePath = relativePath
        self.kind = kind
        self.contentModificationDate = contentModificationDate
        self.mutationExpectation = mutationExpectation
        self.children = children
    }
}

public struct WorkspaceFileTree: Sendable, Equatable {
    public struct Options: Sendable, Equatable {
        public let showAllFiles: Bool

        public init(showAllFiles: Bool) {
            self.showAllFiles = showAllFiles
        }
    }

    public private(set) var root: WorkspaceFileNode
    public private(set) var expandedNodeIDs: Set<WorkspaceFileNode.ID>
    public private(set) var selectedNodeID: WorkspaceFileNode.ID?
    private let nodesByID: [WorkspaceFileNode.ID: WorkspaceFileNode]

    public var selectedNode: WorkspaceFileNode? {
        guard let selectedNodeID else { return nil }
        return nodesByID[selectedNodeID]
    }

    public init(
        root: WorkspaceFileNode,
        expandedNodeIDs: Set<WorkspaceFileNode.ID> = [],
        selectedNodeID: WorkspaceFileNode.ID? = nil
    ) {
        self.root = root
        self.expandedNodeIDs = expandedNodeIDs
        self.selectedNodeID = selectedNodeID
        var index: [WorkspaceFileNode.ID: WorkspaceFileNode] = [:]
        Self.indexNodes(root, into: &index)
        nodesByID = index
    }

    public static func == (lhs: WorkspaceFileTree, rhs: WorkspaceFileTree) -> Bool {
        lhs.root == rhs.root
            && lhs.expandedNodeIDs == rhs.expandedNodeIDs
            && lhs.selectedNodeID == rhs.selectedNodeID
    }

    public static func reconcile(
        previous: WorkspaceFileTree?,
        snapshot: WorkspaceFileSnapshot,
        options: Options
    ) -> WorkspaceFileTree {
        let entries = snapshot.entries
        func pureEntry(at index: Int) -> WorkspacePureEntry {
            let entry = entries[index]
            return WorkspacePureEntry(
                relativePath: entry.relativePath,
                kind: entry.kind,
                identity: entry.identity,
                contentModificationDate: entry.contentModificationDate,
                sidecarIndex: index
            )
        }
        let projected = options.showAllFiles ? entries.indices.map(pureEntry) : entries.indices.compactMap { index in
            entries[index].kind.isVisibleByDefault ? pureEntry(at: index) : nil
        }
        let pure = WorkspacePureTree.reconcile(
            previousExpandedNodeIDs: previous?.expandedNodeIDs ?? [],
            previousSelectedNodeID: previous?.selectedNodeID,
            entries: projected,
            options: WorkspacePureTree.Options(showAllFiles: options.showAllFiles)
        )
        return WorkspaceFileTree(
            root: makeNode(pure.root, entries: entries),
            expandedNodeIDs: pure.expandedNodeIDs,
            selectedNodeID: pure.selectedNodeID
        )
    }

    public mutating func setExpanded(_ isExpanded: Bool, for nodeID: WorkspaceFileNode.ID) {
        if isExpanded {
            expandedNodeIDs.insert(nodeID)
        } else {
            expandedNodeIDs.remove(nodeID)
        }
    }

    public func isExpanded(_ nodeID: WorkspaceFileNode.ID) -> Bool {
        expandedNodeIDs.contains(nodeID)
    }

    public mutating func selectNode(id nodeID: WorkspaceFileNode.ID?) {
        selectedNodeID = nodeID
    }

    public func node(id nodeID: WorkspaceFileNode.ID) -> WorkspaceFileNode? {
        nodesByID[nodeID]
    }

    private static func makeNode(
        _ node: WorkspacePureNode,
        entries: [WorkspaceFileSnapshot.Entry]
    ) -> WorkspaceFileNode {
        let index = node.sidecarIndex
        return WorkspaceFileNode(
            id: node.id,
            name: node.name,
            relativePath: node.relativePath,
            kind: node.kind,
            contentModificationDate: node.contentModificationDate,
            mutationExpectation: entries.indices.contains(index) ? entries[index].mutationExpectation : nil,
            children: node.children.map { makeNode($0, entries: entries) }
        )
    }

    private static func indexNodes(
        _ node: WorkspaceFileNode,
        into index: inout [WorkspaceFileNode.ID: WorkspaceFileNode]
    ) {
        if index[node.id] == nil {
            index[node.id] = node
        }
        for child in node.children {
            indexNodes(child, into: &index)
        }
    }
}

/// Generated, vendored and tool directories (`node_modules`, `dist`, `.next`, …) skipped by default.
public enum WorkspaceIgnoredDirectories {
    /// Lowercased directory names, compared case-insensitively.
    public static let names: Set<String> = [
        ".git", "node_modules", ".build", ".next", ".astro", "deriveddata", "dist", "build",
    ]

    public static func contains(_ name: String) -> Bool {
        names.contains(asciiLowercased(name))
    }

    static func asciiLowercased(_ value: String) -> String {
        guard value.utf8.contains(where: { $0 >= 0x41 && $0 <= 0x5A }) else { return value }
        return value.lowercased()
    }
}

/// How a workspace scan treats `WorkspaceIgnoredDirectories`.
public enum WorkspaceScanPruning: Sendable, Equatable {
    /// Enumerate everything ("Show all files").
    case none
    /// Skip ignored directories and everything under them, except the chain of directories
    /// down to a retained root-relative path and that path itself.
    case ignoredDirectories(retaining: Set<String>)

    func skipsEntry(named name: String, relativePath: String, isDirectory: Bool) -> Bool {
        guard case .ignoredDirectories = self else { return false }
        return PreparedScanPruning(self).skipsEntry(
            named: name,
            relativePath: relativePath,
            isDirectory: isDirectory,
            insideIgnoredSubtree: Self.hasIgnoredAncestor(relativePath)
        )
    }

    private static func hasIgnoredAncestor(_ relativePath: String) -> Bool {
        relativePath.splitOnPathSeparator().dropLast().contains {
            WorkspaceIgnoredDirectories.contains(String($0))
        }
    }
}

/// O(1) hash-indexed pruning state built once per directory scan or watcher filter.
struct PreparedScanPruning: Sendable {
    let isActive: Bool
    let retainedExact: Set<WorkspacePathByteKey>
    let retainedAncestors: Set<WorkspacePathByteKey>

    init(_ pruning: WorkspaceScanPruning) {
        guard case let .ignoredDirectories(retained) = pruning else {
            isActive = false
            retainedExact = []
            retainedAncestors = []
            return
        }
        isActive = true
        var exact = Set<WorkspacePathByteKey>()
        var ancestors = Set<WorkspacePathByteKey>()
        exact.reserveCapacity(retained.count)
        for path in retained {
            let trimmed = path.splitOnPathSeparator(omittingEmptySubsequences: true).joined(separator: "/")
            guard !trimmed.isEmpty else { continue }
            exact.insert(WorkspacePathByteKey(trimmed))
            var prefix = ""
            let parts = trimmed.splitOnPathSeparator(omittingEmptySubsequences: true)
            for component in parts.dropLast() {
                prefix = prefix.isEmpty ? String(component) : "\(prefix)/\(component)"
                ancestors.insert(WorkspacePathByteKey(prefix))
            }
        }
        retainedExact = exact
        retainedAncestors = ancestors
    }

    func isRetainedOrAncestor(_ relativePath: String) -> Bool {
        let key = WorkspacePathByteKey(relativePath)
        return retainedExact.contains(key) || retainedAncestors.contains(key)
    }

    func skipsEntry(
        named name: String,
        relativePath: String,
        isDirectory: Bool,
        insideIgnoredSubtree: Bool
    ) -> Bool {
        guard isActive else { return false }
        let isIgnoredDir = isDirectory && WorkspaceIgnoredDirectories.contains(name)
        guard isIgnoredDir || insideIgnoredSubtree else { return false }
        return !isRetainedOrAncestor(relativePath)
    }
}
