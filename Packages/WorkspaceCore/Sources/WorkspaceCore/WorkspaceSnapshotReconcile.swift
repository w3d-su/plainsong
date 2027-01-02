import Foundation

/// Display stability for expansion and selection.
///
/// A unique provider resource id follows a rename inside one root. Without one,
/// the key is the root-relative UTF-8 path and does not follow a rename.
/// The same key in another root is not the same selection: callers must also
/// match `IOSWorkspaceIdentity`. Duplicate resource ids stay distinct by path.
public struct WorkspaceNodeStabilityKey: Hashable, Sendable {
    public let bytes: [UInt8]
    public init(bytes: [UInt8]) {
        self.bytes = bytes
    }
}

/// UI state bound to one root generation. Node UUIDs are not this identity.
public struct WorkspaceExpansionState: Equatable, Sendable {
    public let workspaceID: IOSWorkspaceIdentity
    public let accessGeneration: UInt64
    public let expandedKeys: Set<WorkspaceNodeStabilityKey>
    public let selectedKey: WorkspaceNodeStabilityKey?

    public init(
        workspaceID: IOSWorkspaceIdentity,
        accessGeneration: UInt64,
        expandedKeys: Set<WorkspaceNodeStabilityKey>,
        selectedKey: WorkspaceNodeStabilityKey?
    ) {
        self.workspaceID = workspaceID
        self.accessGeneration = accessGeneration
        self.expandedKeys = expandedKeys
        self.selectedKey = selectedKey
    }
}

public struct WorkspacePortableNode: Equatable, Sendable {
    public let stabilityKey: WorkspaceNodeStabilityKey?
    public let entryID: UUID?
    public let location: WorkspaceTreeLocation
    public let kind: IOSWorkspaceEntry.Kind?
    public let availability: IOSFileAvailability?
    public let resourceID: IOSWorkspaceResourceIdentity?
    public let children: [Self]

    public init(
        stabilityKey: WorkspaceNodeStabilityKey?,
        entryID: UUID?,
        location: WorkspaceTreeLocation,
        kind: IOSWorkspaceEntry.Kind?,
        availability: IOSFileAvailability?,
        resourceID: IOSWorkspaceResourceIdentity?,
        children: [Self]
    ) {
        self.stabilityKey = stabilityKey
        self.entryID = entryID
        self.location = location
        self.kind = kind
        self.availability = availability
        self.resourceID = resourceID
        self.children = children
    }

    public var relativeSpelling: String? {
        location.relativeSpelling
    }
}

public struct WorkspacePortableTree: Equatable, Sendable {
    public let workspaceID: IOSWorkspaceIdentity
    public let accessGeneration: UInt64
    public let requestID: UUID
    public let root: WorkspacePortableNode
    private let nodesByKey: [WorkspaceNodeStabilityKey: WorkspacePortableNode]

    public init(
        workspaceID: IOSWorkspaceIdentity,
        accessGeneration: UInt64,
        requestID: UUID,
        root: WorkspacePortableNode
    ) {
        self.workspaceID = workspaceID
        self.accessGeneration = accessGeneration
        self.requestID = requestID
        self.root = root
        var index: [WorkspaceNodeStabilityKey: WorkspacePortableNode] = [:]
        Self.indexNodes(root, into: &index)
        nodesByKey = index
    }

    fileprivate init(
        workspaceID: IOSWorkspaceIdentity,
        accessGeneration: UInt64,
        requestID: UUID,
        root: WorkspacePortableNode,
        nodesByKey: [WorkspaceNodeStabilityKey: WorkspacePortableNode]
    ) {
        self.workspaceID = workspaceID
        self.accessGeneration = accessGeneration
        self.requestID = requestID
        self.root = root
        self.nodesByKey = nodesByKey
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.workspaceID == rhs.workspaceID
            && lhs.accessGeneration == rhs.accessGeneration
            && lhs.requestID == rhs.requestID
            && lhs.root == rhs.root
    }

    public func node(stabilityKey: WorkspaceNodeStabilityKey) -> WorkspacePortableNode? {
        nodesByKey[stabilityKey]
    }

    public func stabilityKeys() -> Set<WorkspaceNodeStabilityKey> {
        Set(nodesByKey.keys)
    }

    private static func indexNodes(
        _ node: WorkspacePortableNode,
        into index: inout [WorkspaceNodeStabilityKey: WorkspacePortableNode]
    ) {
        if let key = node.stabilityKey, index[key] == nil { index[key] = node }
        for child in node.children {
            indexNodes(child, into: &index)
        }
    }
}

public enum WorkspaceSnapshotApplication: Equatable, Sendable {
    /// A current snapshot for this root, or a different root with empty UI state.
    case applied(WorkspacePortableTree, WorkspaceExpansionState)
    /// `snapshot` is older than the UI state's generation. The tree is unchanged.
    case rejectedStaleGeneration(WorkspaceExpansionState)
}

public enum WorkspaceSnapshotReconciler {
    private struct Draft {
        let entry: IOSWorkspaceEntry
        let path: WorkspaceRelativePath
        let material: [UInt8]
        let sortKey: WorkspacePathOrder.SiblingKey
        let children: [Self]
    }

    public static func reconcile(
        previous: WorkspaceExpansionState?,
        snapshot: IOSWorkspaceSnapshot
    ) -> WorkspaceSnapshotApplication {
        if let previous, previous.workspaceID == snapshot.workspaceID,
           snapshot.accessGeneration < previous.accessGeneration
        {
            return .rejectedStaleGeneration(previous)
        }
        let tree = makeTree(snapshot)
        guard let previous, previous.workspaceID == snapshot.workspaceID else {
            return .applied(tree, WorkspaceExpansionState(
                workspaceID: snapshot.workspaceID, accessGeneration: snapshot.accessGeneration,
                expandedKeys: [], selectedKey: nil
            ))
        }
        return .applied(tree, WorkspaceExpansionState(
            workspaceID: snapshot.workspaceID,
            accessGeneration: snapshot.accessGeneration,
            expandedKeys: previous.expandedKeys.filter { tree.node(stabilityKey: $0) != nil },
            selectedKey: previous.selectedKey.flatMap { tree.node(stabilityKey: $0) != nil ? $0 : nil }
        ))
    }

    private static func makeTree(_ snapshot: IOSWorkspaceSnapshot) -> WorkspacePortableTree {
        var counts: [[UInt8]: Int] = [:]
        var seenPaths: Set<WorkspacePathByteKey> = []
        let drafts = validate(
            snapshot.entries, parentPath: "", snapshot: snapshot, counts: &counts, seenPaths: &seenPaths
        )
        var index: [WorkspaceNodeStabilityKey: WorkspacePortableNode] = [:]
        let root = WorkspacePortableNode(
            stabilityKey: nil, entryID: nil, location: .root, kind: nil, availability: nil, resourceID: nil,
            children: buildNodes(from: drafts, counts: counts, index: &index)
        )
        return WorkspacePortableTree(
            workspaceID: snapshot.workspaceID, accessGeneration: snapshot.accessGeneration,
            requestID: snapshot.requestID, root: root, nodesByKey: index
        )
    }

    private static func validate(
        _ entries: [IOSWorkspaceEntry],
        parentPath: String,
        snapshot: IOSWorkspaceSnapshot,
        counts: inout [[UInt8]: Int],
        seenPaths: inout Set<WorkspacePathByteKey>
    ) -> [Draft] {
        var drafts: [Draft] = []
        drafts.reserveCapacity(entries.count)
        let prefixBytes = parentPath.isEmpty ? [] : Array(parentPath.utf8) + [0x2F]
        for entry in entries {
            guard entry.location.workspaceID == snapshot.workspaceID,
                  entry.location.accessGeneration == snapshot.accessGeneration,
                  let path = WorkspaceRelativePath(spelling: entry.location.relativePath)
            else { continue }
            let pathBytes = path.byteKey.bytes
            if !prefixBytes.isEmpty, !(pathBytes.count > prefixBytes.count && pathBytes.starts(with: prefixBytes)) {
                continue
            }
            guard seenPaths.insert(path.byteKey).inserted else { continue }
            let material: [UInt8] = entry.location.resourceID.map { [1] + $0.rawValue } ?? ([0] + pathBytes)
            counts[material, default: 0] += 1
            let leaf = path.spelling.lastPathSeparatorIndex.map {
                String(path.spelling[path.spelling.index(after: $0)...])
            } ?? path.spelling
            let children = entry.kind == .directory
                ? validate(
                    entry.children, parentPath: path.spelling, snapshot: snapshot,
                    counts: &counts, seenPaths: &seenPaths
                )
                : []
            drafts.append(Draft(
                entry: entry, path: path, material: material,
                sortKey: WorkspacePathOrder.SiblingKey(path.spelling, siblingName: leaf, parent: parentPath),
                children: children
            ))
        }
        return drafts
    }

    private static func buildNodes(
        from drafts: [Draft],
        counts: [[UInt8]: Int],
        index: inout [WorkspaceNodeStabilityKey: WorkspacePortableNode]
    ) -> [WorkspacePortableNode] {
        drafts.sorted { $0.sortKey.isBefore($1.sortKey) }.map { draft in
            let isDuplicate = counts[draft.material, default: 0] > 1
            // Variant tags and length-delimited fields keep arbitrary provider
            // bytes distinct from a duplicate's resource-plus-path encoding.
            var bytes: [UInt8] = [isDuplicate ? 1 : 0]
            appendField(draft.material, to: &bytes)
            if isDuplicate { appendField(draft.path.byteKey.bytes, to: &bytes) }
            let key = WorkspaceNodeStabilityKey(bytes: bytes)
            let node = WorkspacePortableNode(
                stabilityKey: key, entryID: draft.entry.id, location: .relative(draft.path),
                kind: draft.entry.kind, availability: draft.entry.availability,
                resourceID: draft.entry.location.resourceID,
                children: buildNodes(from: draft.children, counts: counts, index: &index)
            )
            index[key] = node
            return node
        }
    }

    private static func appendField(_ field: [UInt8], to bytes: inout [UInt8]) {
        let length = UInt64(field.count)
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8(truncatingIfNeeded: length >> shift))
        }
        bytes.append(contentsOf: field)
    }
}
