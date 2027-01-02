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
            relativePath: String, kind: WorkspaceFileKind, identity: String?,
            contentModificationDate: Date?, mutationExpectation: WorkspaceItemMutationExpectation? = nil
        ) {
            let joined = relativePath.splitOnPathSeparator(omittingEmptySubsequences: true).joined(separator: "/")
            self.relativePath = relativePath.hasLeadingPathSeparator ? "/\(joined)" : joined
            (self.kind, self.identity, self.contentModificationDate) = (kind, identity, contentModificationDate)
            self.mutationExpectation = mutationExpectation
        }

        public var nodeID: WorkspaceFileNode.ID {
            WorkspaceDisplayNodeID.make(
                identity: identity,
                relativePath: relativePath
            )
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

    public let id, name, relativePath: String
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
        id: ID, name: String, relativePath: String, kind: WorkspaceFileKind,
        contentModificationDate: Date?, mutationExpectation: WorkspaceItemMutationExpectation? = nil,
        children: [WorkspaceFileNode] = []
    ) {
        (self.id, self.name, self.relativePath, self.kind) = (id, name, relativePath, kind)
        (self.contentModificationDate, self.mutationExpectation) = (contentModificationDate, mutationExpectation)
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
        selectedNodeID.flatMap { nodesByID[$0] }
    }

    public init(
        root: WorkspaceFileNode, expandedNodeIDs: Set<WorkspaceFileNode.ID> = [],
        selectedNodeID: WorkspaceFileNode.ID? = nil
    ) {
        var index: [WorkspaceFileNode.ID: WorkspaceFileNode] = [:]
        func visit(_ node: WorkspaceFileNode) {
            if index[node.id] == nil { index[node.id] = node }
            for child in node.children {
                visit(child)
            }
        }
        visit(root)
        self.init(root: root, expandedNodeIDs: expandedNodeIDs, selectedNodeID: selectedNodeID, nodesByID: index)
    }

    private init(
        root: WorkspaceFileNode, expandedNodeIDs: Set<WorkspaceFileNode.ID>,
        selectedNodeID: WorkspaceFileNode.ID?, nodesByID: [WorkspaceFileNode.ID: WorkspaceFileNode]
    ) {
        (self.root, self.expandedNodeIDs, self.selectedNodeID, self.nodesByID) = (
            root, expandedNodeIDs, selectedNodeID, nodesByID
        )
    }

    public static func == (lhs: WorkspaceFileTree, rhs: WorkspaceFileTree) -> Bool {
        lhs.root == rhs.root && lhs.expandedNodeIDs == rhs.expandedNodeIDs && lhs.selectedNodeID == rhs.selectedNodeID
    }

    public static func reconcile(
        previous: WorkspaceFileTree?, snapshot: WorkspaceFileSnapshot, options: Options
    ) -> WorkspaceFileTree {
        let entries = snapshot.entries
        var projected: [WorkspacePureEntry] = []
        projected.reserveCapacity(entries.count)
        for idx in entries.indices {
            let entry = entries[idx]
            guard options.showAllFiles || entry.kind.isVisibleByDefault else { continue }
            projected.append(.init(
                relativePath: entry.relativePath, kind: entry.kind, identity: entry.identity,
                contentModificationDate: entry.contentModificationDate, sidecarIndex: idx
            ))
        }
        let pure = WorkspacePureTree.reconcile(
            previousExpandedNodeIDs: previous?.expandedNodeIDs ?? [], previousSelectedNodeID: previous?.selectedNodeID,
            entries: projected, options: .init(showAllFiles: options.showAllFiles)
        )
        var index: [WorkspaceFileNode.ID: WorkspaceFileNode] = [:]
        index.reserveCapacity(projected.count + 1)
        func makeNode(_ node: WorkspacePureNode) -> WorkspaceFileNode {
            let exp = entries.indices.contains(node.sidecarIndex) ? entries[node.sidecarIndex].mutationExpectation : nil
            let built = WorkspaceFileNode(
                id: node.id, name: node.name, relativePath: node.relativePath, kind: node.kind,
                contentModificationDate: node.contentModificationDate, mutationExpectation: exp,
                children: node.children.map(makeNode)
            )
            if index[built.id] == nil { index[built.id] = built }
            return built
        }
        let root = makeNode(pure.root)
        return .init(
            root: root, expandedNodeIDs: pure.expandedNodeIDs,
            selectedNodeID: pure.selectedNodeID, nodesByID: index
        )
    }

    public mutating func setExpanded(_ isExpanded: Bool, for nodeID: WorkspaceFileNode.ID) {
        if isExpanded { expandedNodeIDs.insert(nodeID) } else { expandedNodeIDs.remove(nodeID) }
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
}

/// Generated, vendored and tool directories (`node_modules`, `dist`, `.next`, …) that a blog
/// workspace never edits. Search always skips paths through them; the Files scan skips them in
/// the default Markdown-only mode and enumerates them only when "Show all files" is on.
public enum WorkspaceIgnoredDirectories {
    /// Lowercased directory names, compared case-insensitively.
    public static let names: Set<String> = [
        ".git", "node_modules", ".build", ".next", ".astro", "deriveddata", "dist", "build",
    ]

    public static func contains(_ name: String) -> Bool {
        names.contains(asciiLowercased(name))
    }

    static func asciiLowercased(_ value: String) -> String {
        value.utf8.contains(where: { $0 >= 0x41 && $0 <= 0x5A }) ? value.lowercased() : value
    }
}

/// How a workspace scan treats `WorkspaceIgnoredDirectories`.
public enum WorkspaceScanPruning: Sendable, Equatable {
    case none, ignoredDirectories(retaining: Set<String>)

    /// Whether the scan skips the entry at root-relative `relativePath` and, for a
    /// directory, everything under it.
    func skipsEntry(named name: String, relativePath: String, isDirectory: Bool) -> Bool {
        guard case .ignoredDirectories = self else { return false }
        let inside = relativePath.splitOnPathSeparator().dropLast()
            .contains { WorkspaceIgnoredDirectories.contains(String($0)) }
        return PreparedScanPruning(self).skipsEntry(
            named: name,
            relativePath: relativePath,
            isDirectory: isDirectory,
            insideIgnoredSubtree: inside
        )
    }
}

/// O(1) hash-indexed pruning state built once per directory scan or watcher filter.
/// `String` rather than byte keys: a retained path can come from a URL that spells `é` in
/// another Unicode form than the disk does.
struct PreparedScanPruning: Sendable {
    let isActive: Bool
    let retainedExact, retainedAncestors: Set<String>

    init(_ pruning: WorkspaceScanPruning) {
        guard case let .ignoredDirectories(retained) = pruning else {
            (isActive, retainedExact, retainedAncestors) = (false, [], [])
            return
        }
        isActive = true
        var exact = Set<String>(minimumCapacity: retained.count), ancestors = Set<String>()
        for path in retained {
            let parts = path.splitOnPathSeparator(omittingEmptySubsequences: true)
            guard !parts.isEmpty else { continue }
            exact.insert(parts.joined(separator: "/"))
            var prefix = ""
            for part in parts.dropLast() {
                prefix = prefix.isEmpty ? String(part) : "\(prefix)/\(part)"
                ancestors.insert(prefix)
            }
        }
        (retainedExact, retainedAncestors) = (exact, ancestors)
    }

    func isRetainedOrAncestor(_ relativePath: String) -> Bool {
        retainedExact.contains(relativePath) || retainedAncestors.contains(relativePath)
    }

    func skipsEntry(named name: String, relativePath: String, isDirectory: Bool, insideIgnoredSubtree: Bool) -> Bool {
        guard isActive,
              insideIgnoredSubtree || (isDirectory && WorkspaceIgnoredDirectories.contains(name)) else { return false }
        return !isRetainedOrAncestor(relativePath)
    }
}
