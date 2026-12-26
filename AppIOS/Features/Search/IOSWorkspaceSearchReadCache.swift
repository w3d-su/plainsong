import Foundation
import WorkspaceCore

/// Bounded LRU text cache of files read by earlier searches, keyed by grant generation and path.
/// Only successful reads and size or encoding refusals are kept; anything else retries.
struct IOSWorkspaceSearchReadCache {
    static let maximumBytes = 32 * 1024 * 1024

    /// Compared by exact UTF-8 bytes. A joined `String` key equated canonically equivalent
    /// paths (NFC and NFD spellings are different files) and let a path containing the
    /// separator match another file's key.
    struct Key: Hashable {
        let workspace: UUID
        let generation: UInt64
        let path: [UInt8]
    }

    private struct Node {
        var load: IOSWorkspaceSearchController.Load
        var size: Int
        var prev: Key?
        var next: Key?
    }

    private var entries: [Key: Node] = [:]
    private var head: Key?
    private var tail: Key?
    private var bytes = 0
    /// Bumped when any entry is dropped, so a read already in flight cannot cache
    /// the text it fetched before that drop.
    private var revision: UInt64 = 0

    var count: Int {
        entries.count
    }

    var epoch: UInt64 {
        revision
    }

    mutating func removeAll() {
        entries.removeAll()
        head = nil
        tail = nil
        bytes = 0
        revision &+= 1
    }

    mutating func load(_ location: IOSFileLocation) -> IOSWorkspaceSearchController.Load? {
        let key = Self.key(location.workspaceID, location.accessGeneration, location.relativePath)
        guard let node = entries[key] else { return nil }
        moveToHead(key)
        return node.load
    }

    mutating func store(_ load: IOSWorkspaceSearchController.Load, for location: IOSFileLocation) {
        let size = if case let .text(text) = load {
            text.utf8.count
        } else {
            0
        }
        guard size <= Self.maximumBytes else { return }
        let key = Self.key(location.workspaceID, location.accessGeneration, location.relativePath)
        if entries[key] != nil {
            unlinkAndDelete(key)
        }
        while bytes + size > Self.maximumBytes, let evicted = tail {
            unlinkAndDelete(evicted)
        }
        let oldHead = head
        entries[key] = Node(load: load, size: size, prev: nil, next: oldHead)
        if let oldHead {
            entries[oldHead]?.prev = key
        } else {
            tail = key
        }
        head = key
        bytes += size
    }

    /// The open document is searched from its live buffer; its disk text is dropped so a
    /// later search after switching documents reads the saved file again.
    mutating func remove(_ open: IOSWorkspaceSearchOpenDocument) {
        let workspace = open.workspaceID.rawValue
        let path = Array(open.relativePath.utf8)
        let matching = entries.keys.filter { $0.workspace == workspace && $0.path == path }
        guard !matching.isEmpty else { return }
        for key in matching {
            unlinkAndDelete(key)
        }
        revision &+= 1
    }

    mutating func remove(_ location: IOSFileLocation) {
        let key = Self.key(location.workspaceID, location.accessGeneration, location.relativePath)
        if entries[key] != nil {
            unlinkAndDelete(key)
        }
        revision &+= 1
    }

    private mutating func moveToHead(_ key: Key) {
        guard head != key, let node = entries[key] else { return }
        if let prev = node.prev {
            entries[prev]?.next = node.next
        }
        if let next = node.next {
            entries[next]?.prev = node.prev
        } else {
            tail = node.prev
        }
        let oldHead = head
        entries[key]?.prev = nil
        entries[key]?.next = oldHead
        if let oldHead {
            entries[oldHead]?.prev = key
        }
        head = key
    }

    private mutating func unlinkAndDelete(_ key: Key) {
        guard let node = entries.removeValue(forKey: key) else { return }
        bytes -= node.size
        if let prev = node.prev {
            entries[prev]?.next = node.next
        } else {
            head = node.next
        }
        if let next = node.next {
            entries[next]?.prev = node.prev
        } else {
            tail = node.prev
        }
    }

    private static func key(_ workspace: IOSWorkspaceIdentity, _ generation: UInt64, _ path: String) -> Key {
        Key(workspace: workspace.rawValue, generation: generation, path: Array(path.utf8))
    }
}
