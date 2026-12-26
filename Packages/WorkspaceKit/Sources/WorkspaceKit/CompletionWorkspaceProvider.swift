import Foundation
import MarkdownCore

public enum CompletionWorkspaceProviderError: Error, Equatable {
    case currentFileOutsideWorkspace, workspaceEntryEscapesRoot(String)
}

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

    public func workspace(base: CompletionWorkspaceBase, currentText: String) -> CompletionWorkspace {
        CompletionWorkspace(
            currentFilePath: base.currentFilePath, markdownFilePaths: base.markdownFilePaths,
            imageFilePaths: base.imageFilePaths, currentFileHeadingAnchors: Self.headingAnchors(in: currentText),
            frontmatterKeys: base.frontmatterKeys,
            componentNames: base.currentFileKind == .mdx ? MDXImportParser.componentNames(in: currentText) : []
        )
    }

    public func workspace(
        rootURL: URL?, currentFileURL: URL?, currentText: String, tree: WorkspaceFileTree?
    ) throws -> CompletionWorkspace {
        guard let rootURL, let currentFileURL, let tree else {
            let isMDX = currentFileURL.flatMap(FileKind.init(url:)) == .mdx
            return CompletionWorkspace(
                currentFilePath: currentFileURL?.lastPathComponent,
                currentFileHeadingAnchors: Self.headingAnchors(in: currentText),
                componentNames: isMDX ? MDXImportParser.componentNames(in: currentText) : []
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
                guard let text = try Self.frontmatterPrefixTextThrowing(rootAuthority: root, relativePath: path)
                else { continue }
                for key in Self.frontmatterKeys(in: text) where seen.insert(key).inserted {
                    keys.append(key)
                }
            }
        }
        return keys
    }
}

extension CompletionWorkspaceProvider {
    static func frontmatterPrefixText(at location: WorkspaceFileSystemLocation) -> String? {
        try? frontmatterPrefixTextThrowing(rootAuthority: location.rootAuthority, relativePath: location.relativePath)
    }

    static func frontmatterPrefixTextThrowing(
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

    static func completeLines(of text: String) -> String {
        text.utf8.lastIndex(where: { $0 == 0x0A || $0 == 0x0D }).flatMap { String(text.utf8[...$0]) } ?? ""
    }

    static func decodedUTF8Prefix(_ data: Data, mayEndInsideScalar: Bool) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        guard mayEndInsideScalar else { return nil }
        for drop in 1 ... 3 where data.count > drop {
            if let text = String(data: data.dropLast(drop), encoding: .utf8) { return text }
        }
        return nil
    }

    static func frontmatterKeys(in text: String) -> [String] {
        guard let fm = MarkdownFenceScanner.frontmatter(in: text), fm.format == .yaml else { return [] }
        var keys: [String] = [], blockIndent: Int?
        let content = (text as NSString).substring(with: fm.contentRange)
        for line in content.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let indent = line.prefix { $0 == " " || $0 == "\t" }.count
            if let bi = blockIndent { if indent > bi { continue }; blockIndent = nil }
            guard !trimmed.hasPrefix("#"),
                  !(trimmed.hasPrefix("-") && (trimmed.count == 1 || trimmed.dropFirst().first?.isWhitespace == true)),
                  let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { keys.append(key) }
            if isBlockScalar(trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)) {
                blockIndent = indent
            }
        }
        return keys
    }

    static func headingAnchors(in text: String) -> [String] {
        let body: Substring = if let fm = MarkdownFenceScanner.frontmatter(in: text) {
            text[String.Index(
                utf16Offset: min(fm.range.location + fm.range.length, (text as NSString).length),
                in: text
            )...]
        } else { text.first == "\u{FEFF}" ? text.dropFirst() : text[...] }
        var anchors: [String] = [], openFence: (ch: Character, count: Int)?
        for line in body.split(whereSeparator: \.isNewline) {
            if updateFence(&openFence, line: line) { continue }
            let count = line.prefix { $0 == "#" }.count
            guard (1 ... 6).contains(count), line.dropFirst(count).first?.isWhitespace == true else { continue }
            let anchor = slug(line.dropFirst(count).trimmingCharacters(in: .whitespaces))
            if !anchor.isEmpty { anchors.append("#\(anchor)") }
        }
        return anchors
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
        return rest.allSatisfy { $0 == "-" || $0 == "+" || ("1" ... "9").contains($0) } || rest.first?
            .isWhitespace == true || rest.contains("#")
    }

    private static func updateFence(_ fence: inout (ch: Character, count: Int)?, line: Substring) -> Bool {
        let trimmed = line.drop { $0 == " " || $0 == "\t" }
        if let cur = fence {
            let count = trimmed.prefix { $0 == cur.ch }.count
            if count >= cur.count, trimmed.dropFirst(count).allSatisfy({ $0 == " " || $0 == "\t" }) { fence = nil }
            return true
        }
        guard let ch = trimmed.first, ch == "`" || ch == "~" else { return false }
        let count = trimmed.prefix { $0 == ch }.count
        guard count >= 3, ch == "~" || !trimmed.dropFirst(count).contains("`") else { return false }
        fence = (ch, count)
        return true
    }

    private static func slug(_ heading: String) -> String {
        var out = "", prevSep = false
        for sc in heading.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(sc) {
                out.unicodeScalars.append(sc)
                prevSep = false
            } else if CharacterSet.whitespacesAndNewlines.contains(sc) || sc == "-" || sc == "_", !out.isEmpty,
                      !prevSep
            {
                out.append("-")
                prevSep = true
            }
        }
        while out.hasSuffix("-") {
            out.removeLast()
        }
        return out
    }
}
