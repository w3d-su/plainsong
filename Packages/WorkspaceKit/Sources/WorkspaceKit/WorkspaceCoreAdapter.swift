import Foundation
import WorkspaceCore

/// Builds the Mac tree through WorkspaceCore, then puts each physical proof back.
///
/// The sidecar index is the snapshot's entry position. Path strings are not the
/// lookup key: canonically equivalent spellings keep distinct proofs.
enum WorkspaceCoreAdapter {
    static func reconcile(
        previous: WorkspaceFileTree?,
        snapshot: WorkspaceFileSnapshot,
        options: WorkspaceFileTree.Options
    ) -> WorkspaceFileTree {
        let entries = snapshot.entries
        func pureEntry(at index: Int) -> WorkspacePureEntry {
            let entry = entries[index]
            return WorkspacePureEntry(relativePath: entry.relativePath, kind: entry.kind, identity: entry.identity,
                                      contentModificationDate: entry.contentModificationDate, sidecarIndex: index)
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
            root: macNode(pure.root, entries: entries),
            expandedNodeIDs: pure.expandedNodeIDs,
            selectedNodeID: pure.selectedNodeID
        )
    }

    private static func macNode(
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
            children: node.children.map { macNode($0, entries: entries) }
        )
    }
}
