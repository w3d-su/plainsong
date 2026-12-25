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

/// UTF-8 identity of a path spelling. NFC and NFD stay distinct.
public struct WorkspacePathByteKey: Hashable, Comparable, Sendable {
    public let bytes: [UInt8]

    public init(_ path: String) {
        bytes = Array(path.utf8)
    }

    init(_ substring: Substring) {
        bytes = Array(substring.utf8)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.bytes.lexicographicallyPrecedes(rhs.bytes)
    }

    public var asciiHex: String {
        String(unsafeUninitializedCapacity: bytes.count * 2) { buffer in
            var out = 0
            for byte in bytes {
                buffer[out] = Self.hexByte(byte >> 4)
                buffer[out + 1] = Self.hexByte(byte & 0x0F)
                out += 2
            }
            return out
        }
    }

    private static func hexByte(_ nibble: UInt8) -> UInt8 {
        nibble < 10 ? 48 + nibble : 87 + nibble
    }
}

public enum WorkspacePathOrder {
    private static let comparisonOptions: String.CompareOptions = [.caseInsensitive, .numeric]

    public static func isBefore(_ first: String, _ second: String) -> Bool {
        let comparison = first.compare(second, options: comparisonOptions)
        if comparison != .orderedSame {
            return comparison == .orderedAscending
        }
        return first.utf8.lexicographicallyPrecedes(second.utf8)
    }

    struct SiblingKey {
        private static let maximumDigitRun = 9
        private let path: String
        private let ascii: [UInt8]?

        init(_ path: String, siblingName: String, parent: String) {
            self.path = path
            let prefixBytes = parent.isEmpty ? 0 : parent.utf8.count + 1
            var name = siblingName
            ascii = path.utf8.count == prefixBytes + name.utf8.count ? name.withUTF8(Self.asciiKey) : nil
        }

        func isBefore(_ other: Self) -> Bool {
            guard let ascii, let otherASCII = other.ascii else {
                return WorkspacePathOrder.isBefore(path, other.path)
            }
            return ascii == otherASCII
                ? path.utf8.lexicographicallyPrecedes(other.path.utf8)
                : ascii.lexicographicallyPrecedes(otherASCII)
        }

        private static func asciiKey(_ bytes: UnsafeBufferPointer<UInt8>) -> [UInt8]? {
            let zero: UInt8 = 48
            var key: [UInt8] = []
            key.reserveCapacity(bytes.count)
            var index = 0
            while index < bytes.count {
                let byte = bytes[index]
                guard byte < 128 else { return nil }
                if (48 ... 57).contains(byte) {
                    let start = index
                    repeat {
                        index += 1
                    } while index < bytes.count && (48 ... 57).contains(bytes[index])
                    guard index - start <= maximumDigitRun else {
                        return nil
                    }
                    let significant = bytes[start ..< index].drop(while: { $0 == zero })
                    key.append(zero)
                    key.append(UInt8(significant.count))
                    key.append(contentsOf: significant)
                } else {
                    key.append((65 ... 90).contains(byte) ? byte + 32 : byte)
                    index += 1
                }
            }
            return key
        }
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
