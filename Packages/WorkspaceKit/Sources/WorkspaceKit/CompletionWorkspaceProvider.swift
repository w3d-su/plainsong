import Foundation
import MarkdownCore

public enum CompletionWorkspaceProviderError: Error, Equatable {
    case currentFileOutsideWorkspace, workspaceEntryEscapesRoot(String)
}

/// Completion metadata that depends on the installed workspace capture and the current
/// file's location, but not on the current file's text.
public struct CompletionWorkspaceBase: Sendable, Equatable {
    public let currentFilePath: String
    public let currentFileKind: FileKind?
    public let markdownFilePaths, imageFilePaths, frontmatterKeys: [String]

    public init(
        currentFilePath: String, currentFileKind: FileKind?,
        markdownFilePaths: [String], imageFilePaths: [String], frontmatterKeys: [String]
    ) {
        (self.currentFilePath, self.currentFileKind) = (currentFilePath, currentFileKind)
        (self.markdownFilePaths, self.imageFilePaths, self.frontmatterKeys) = (
            markdownFilePaths,
            imageFilePaths,
            frontmatterKeys
        )
    }
}

public struct CompletionWorkspaceProvider: Sendable {
    /// Frontmatter sits at the start of a file; reading a bounded prefix keeps a typing pause
    /// from loading (and hashing) whole sibling documents. A sibling whose frontmatter does
    /// not close within this many bytes offers no keys.
    static let siblingFrontmatterPrefixByteLimit = 32 * 1024
    private static let peekBytes = 4 * 1024, maxSiblingReads = 50

    public init() {}

    public func workspace(
        rootURL: URL, currentFileURL: URL, currentText: String, snapshot: WorkspaceFileSnapshot
    ) throws -> CompletionWorkspace {
        let root = try WorkspaceFileSystemRootAuthority(rootURL: rootURL)
        guard let loc = try? root.canonicalizedLocation(forFileURL: currentFileURL) else {
            throw CompletionWorkspaceProviderError.currentFileOutsideWorkspace
        }
        return try workspace(
            rootAuthority: root,
            currentFileLocation: loc,
            currentText: currentText,
            snapshot: snapshot
        )
    }

    public func workspace(
        rootAuthority: WorkspaceFileSystemRootAuthority, currentFileLocation: WorkspaceFileSystemLocation,
        currentText: String, snapshot: WorkspaceFileSnapshot
    ) throws -> CompletionWorkspace {
        try workspace(
            base: workspaceBase(
                rootAuthority: rootAuthority,
                currentFileLocation: currentFileLocation,
                snapshot: snapshot
            ),
            currentText: currentText
        )
    }

    /// The workspace-derived half of completion metadata: snapshot paths and the sibling
    /// frontmatter keys. It depends only on the installed capture and the current file's
    /// location, so callers cache it per capture and recompute only `workspace(base:...)`
    /// while the user types.
    public func workspaceBase(
        rootAuthority: WorkspaceFileSystemRootAuthority, currentFileLocation: WorkspaceFileSystemLocation,
        snapshot: WorkspaceFileSnapshot
    ) throws -> CompletionWorkspaceBase {
        guard currentFileLocation.rootAuthority == rootAuthority else {
            throw CompletionWorkspaceProviderError.currentFileOutsideWorkspace
        }
        let byPath: (String, String) -> Bool = { WorkspacePathByteKey($0) < WorkspacePathByteKey($1) }
        let mdPaths = snapshot.entries.filter(\.kind.isEditableMarkdown).map(\.relativePath).sorted(by: byPath)
        let imgPaths = snapshot.entries.filter { $0.kind == .image }.map(\.relativePath).sorted(by: byPath)
        for path in mdPaths + imgPaths where (try? rootAuthority.location(relativePath: path)) == nil {
            throw CompletionWorkspaceProviderError.workspaceEntryEscapesRoot(path)
        }
        return try .init(
            currentFilePath: currentFileLocation.relativePath,
            currentFileKind: FileKind(url: currentFileLocation.fileURL),
            markdownFilePaths: mdPaths, imageFilePaths: imgPaths,
            frontmatterKeys: siblingKeys(rootAuthority, current: currentFileLocation.relativePath, mdPaths: mdPaths)
        )
    }

    /// Combines a cached base with metadata derived from the current text only.
    public func workspace(base: CompletionWorkspaceBase, currentText: String) -> CompletionWorkspace {
        let document = CompletionDocument(text: currentText, fileKind: base.currentFileKind)
        return CompletionWorkspace(
            currentFilePath: base.currentFilePath,
            markdownFilePaths: base.markdownFilePaths,
            imageFilePaths: base.imageFilePaths,
            currentFileHeadingAnchors: document.headingAnchors,
            frontmatterKeys: base.frontmatterKeys,
            componentNames: document.componentNames
        )
    }

    public func workspace(
        rootURL: URL?, currentFileURL: URL?, currentText: String, tree: WorkspaceFileTree?
    ) throws -> CompletionWorkspace {
        guard let rootURL, let currentFileURL, let tree else {
            let document = CompletionDocument(text: currentText, fileKind: currentFileURL.flatMap(FileKind.init(url:)))
            return CompletionWorkspace(
                currentFilePath: currentFileURL?.lastPathComponent,
                currentFileHeadingAnchors: document.headingAnchors,
                componentNames: document.componentNames
            )
        }
        return try workspace(
            rootURL: rootURL, currentFileURL: currentFileURL, currentText: currentText,
            snapshot: .init(entries: entries(in: tree.root))
        )
    }

    private func entries(in node: WorkspaceFileNode) -> [WorkspaceFileSnapshot.Entry] {
        node.children.flatMap { ch in
            [.init(
                relativePath: ch.relativePath,
                kind: ch.kind,
                identity: ch.id,
                contentModificationDate: ch.contentModificationDate
            )]
                + entries(in: ch)
        }
    }

    private func siblingKeys(_ root: WorkspaceFileSystemRootAuthority, current: String,
                             mdPaths: [String]) throws -> [String]
    {
        var keys: [String] = [], seen = Set<String>()
        let curKey = WorkspacePathByteKey(current)
        let siblings = mdPaths.lazy.filter { WorkspacePathByteKey($0) != curKey }.prefix(Self.maxSiblingReads)
        try SecurityScopedAccess.withAccess(to: root.securityScopedURL) {
            for path in siblings {
                try Task.checkCancellation()
                guard let text = try Self.frontmatterPrefixText(rootAuthority: root, relativePath: path)
                else { continue }
                for key in Self.frontmatterKeys(in: text) where seen.insert(key).inserted {
                    keys.append(key)
                }
            }
            // The reads use the retained root descriptor, which still works after the folder moved away.
            if (try? root.validateCanonicalBinding()) == nil {
                try Task.checkCancellation()
                keys = []
            }
        }
        return keys
    }
}

extension CompletionWorkspaceProvider {
    /// Reads at most `siblingFrontmatterPrefixByteLimit` bytes with one
    /// no-follow open under the retained root descriptor. No digest is computed: completion only needs keys.
    static func frontmatterPrefixText(
        rootAuthority: WorkspaceFileSystemRootAuthority, relativePath: String
    ) throws -> String? {
        guard WorkspaceSearchCandidatePlanner.hasMarkdownExtension(relativePath),
              let peek = try readPrefix(rootAuthority, relativePath, limit: peekBytes), startsWithYAML(peek.data)
        else { return nil }
        let truncated = peek.metadata.byteCount > Int64(peek.data.count)
        if truncated, let text = decodeComplete(peek.data, truncated: true),
           MarkdownFenceScanner.frontmatter(in: text) != nil
        {
            return text
        }
        let res: WorkspaceAnchoredFileSystem.ReadResult
        if truncated {
            guard let full = try readPrefix(rootAuthority, relativePath, limit: siblingFrontmatterPrefixByteLimit)
            else { return nil }
            res = full
        } else { res = peek }
        return decodeComplete(res.data, truncated: res.metadata.byteCount > Int64(res.data.count))
    }

    /// `text` through its last line terminator. A bounded read can stop inside a line whose
    /// start reads as a closing fence, such as the `---` of `----`.
    static func completeLines(of text: String) -> String {
        text.utf8.lastIndex(where: { $0 == 0x0A || $0 == 0x0D }).flatMap { String(text.utf8[...$0]) } ?? ""
    }

    /// A bounded read can stop inside a multi-byte scalar. Drop at most the three bytes of an
    /// incomplete trailing scalar; anything else that is not UTF-8 is rejected as before.
    static func decodedUTF8Prefix(_ data: Data, mayEndInsideScalar: Bool) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        guard mayEndInsideScalar else { return nil }
        for drop in 1 ... 3 where data.count > drop {
            if let text = String(data: data.dropLast(drop), encoding: .utf8) { return text }
        }
        return nil
    }

    /// The `key:` names on the content lines of the leading YAML block in `text`, as
    /// `MarkdownFenceScanner` reads the block: none for a TOML (`+++`) block or an
    /// unclosed opener.
    static func frontmatterKeys(in text: String) -> [String] {
        guard let fm = MarkdownFenceScanner.frontmatter(in: text), fm.format == .yaml else { return [] }
        var keys: [String] = [], blockIndent: Int?
        let content = (text as NSString).substring(with: fm.contentRange)
        for line in content.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
            var trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var indent = line.prefix { $0 == " " || $0 == "\t" }.count
            if let bi = blockIndent {
                if indent > bi { continue }
                blockIndent = nil
            }
            // The key on a list item's own line is not offered, but its value may be a block scalar.
            var itemIndent: Int?
            while trimmed.first == "-", trimmed.dropFirst().first?.isWhitespace != false {
                let rest = trimmed.dropFirst().drop(while: \.isWhitespace)
                (itemIndent, indent, trimmed) = (indent, indent + trimmed.count - rest.count, String(rest))
            }
            if itemIndent != nil, isBlockScalar(trimmed) { blockIndent = itemIndent }
            guard !trimmed.hasPrefix("#"), let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty, itemIndent == nil { keys.append(key) }
            if isBlockScalar(trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)) {
                blockIndent = indent
            }
        }
        return keys
    }

    private static func readPrefix(
        _ root: WorkspaceFileSystemRootAuthority, _ path: String, limit: Int
    ) throws -> WorkspaceAnchoredFileSystem.ReadResult? {
        do {
            return try WorkspaceAnchoredFileSystem.fastReadOnly(
                rootAuthority: root,
                relativePath: path,
                maximumByteCount: limit
            )
        } catch {
            if error is CancellationError || (error as? WorkspaceAnchoredFileSystemError) ==
                .cancelled { throw CancellationError() }
            return nil
        }
    }

    private static func decodeComplete(_ data: Data, truncated: Bool) -> String? {
        decodedUTF8Prefix(data, mayEndInsideScalar: truncated).map { truncated ? completeLines(of: $0) : $0 }
    }

    private static func startsWithYAML(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            let off = raw.count >= 3 && raw[0] == 0xEF && raw[1] == 0xBB && raw[2] == 0xBF ? 3 : 0
            guard raw.count >= off + 3, raw[off] == 0x2D, raw[off + 1] == 0x2D,
                  raw[off + 2] == 0x2D else { return false }
            guard off + 3 < raw.count else { return true }
            let next = raw[off + 3]
            return next == 0x0A || next == 0x0D || next == 0x20 || next == 0x09
        }
    }

    private static func isBlockScalar(_ val: String) -> Bool {
        guard let ch = val.first, ch == "|" || ch == ">" else { return false }
        let rest = val.dropFirst()
        return rest.allSatisfy {
            $0 == "-" || $0 == "+" || ("1" ... "9").contains($0)
        } || rest.first?.isWhitespace == true || rest.contains("#")
    }
}
