import Foundation

/// Path separator operations over UTF-8 bytes (`0x2F`), matching POSIX even when a
/// combining scalar follows `/`.
public extension Substring {
    var hasLeadingPathSeparator: Bool {
        utf8.first == 0x2F
    }

    var hasTrailingPathSeparator: Bool {
        utf8.last == 0x2F
    }

    var containsPathSeparator: Bool {
        utf8.contains(0x2F)
    }

    var lastPathSeparatorIndex: Index? {
        utf8.lastIndex(of: 0x2F)
    }

    func splitOnPathSeparator(omittingEmptySubsequences: Bool = true) -> [Substring] {
        utf8.split(separator: 0x2F, omittingEmptySubsequences: omittingEmptySubsequences)
            .map { self[$0.startIndex ..< $0.endIndex] }
    }
}

public extension String {
    var hasLeadingPathSeparator: Bool {
        utf8.first == 0x2F
    }

    var hasTrailingPathSeparator: Bool {
        utf8.last == 0x2F
    }

    var containsPathSeparator: Bool {
        utf8.contains(0x2F)
    }

    var lastPathSeparatorIndex: Index? {
        utf8.lastIndex(of: 0x2F)
    }

    func splitOnPathSeparator(omittingEmptySubsequences: Bool = true) -> [Substring] {
        self[...].splitOnPathSeparator(omittingEmptySubsequences: omittingEmptySubsequences)
    }
}

public enum WorkspaceRelativePathRejection: Equatable, Sendable {
    case emptyLeaf
    case absolutePath
    case nulByte
    case parentTraversal
}

/// A lexical relative path preserving caller UTF-8 bytes and rejecting hostile forms.
public struct WorkspaceRelativePath: Hashable, Sendable {
    public let spelling: String

    public var byteKey: WorkspacePathByteKey {
        WorkspacePathByteKey(spelling)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.byteKey == rhs.byteKey
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(byteKey)
    }

    public init?(spelling: String) {
        guard Self.rejection(for: spelling) == nil else { return nil }
        self.spelling = spelling
    }

    public static func rejection(for path: String) -> WorkspaceRelativePathRejection? {
        rejection(for: path, allowingRedundantSeparators: false)
    }

    static func rejection(
        for path: String,
        allowingRedundantSeparators: Bool
    ) -> WorkspaceRelativePathRejection? {
        if path.isEmpty { return .emptyLeaf }
        if path.hasLeadingPathSeparator { return .absolutePath }
        if path.utf8.contains(0) { return .nulByte }
        let components = path.splitOnPathSeparator(omittingEmptySubsequences: allowingRedundantSeparators)
        if components.contains(where: { $0 == ".." }) { return .parentTraversal }
        if components.isEmpty || components.contains(where: { $0.isEmpty || $0 == "." }) {
            return .emptyLeaf
        }
        return nil
    }
}

/// Root is a distinct marker. An empty leaf is not a root and does not parse.
public enum WorkspaceTreeLocation: Hashable, Sendable {
    case root
    case relative(WorkspaceRelativePath)

    public static func file(spelling: String) -> Self? {
        WorkspaceRelativePath(spelling: spelling).map(relative)
    }

    public var relativeSpelling: String? {
        switch self {
        case .root: nil
        case let .relative(path): path.spelling
        }
    }
}
