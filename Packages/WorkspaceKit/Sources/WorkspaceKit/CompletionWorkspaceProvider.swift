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
        self.currentFilePath = currentFilePath; self.currentFileKind = currentFileKind
        self.markdownFilePaths = markdownFilePaths; self.imageFilePaths = imageFilePaths
        self.frontmatterKeys = frontmatterKeys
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
        guard let loc = try? root.canonicalizedLocation(forFileURL: currentFileURL)
        else { throw CompletionWorkspaceProviderError.currentFileOutsideWorkspace }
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
        node.children.flatMap {
            [.init(relativePath: $0.relativePath, kind: $0.kind, identity: $0.id,
                   contentModificationDate: $0.contentModificationDate)] + entries(in: $0)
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
                keys.append(contentsOf: Self.frontmatterKeys(in: text).filter { seen.insert($0).inserted })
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
           MarkdownFenceScanner.frontmatter(in: text) != nil { return text }
        guard let res = truncated
            ? try readPrefix(rootAuthority, relativePath, limit: siblingFrontmatterPrefixByteLimit) : peek
        else { return nil }
        return decodeComplete(res.data, truncated: res.metadata.byteCount > Int64(res.data.count))
    }

    static func completeLines(of text: String) -> String {
        text.utf8.lastIndex(where: { $0 == 0x0A || $0 == 0x0D }).flatMap { String(text.utf8[...$0]) } ?? ""
    }

    static func decodedUTF8Prefix(_ data: Data, mayEndInsideScalar: Bool) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        guard mayEndInsideScalar else { return nil }
        return (1 ... 3).lazy.filter { data.count > $0 }
            .compactMap { String(data: data.dropLast($0), encoding: .utf8) }.first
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
            let rest = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if isBlockScalar(rest) { blockIndent = indent }
        }
        return keys
    }

    static func headingAnchors(in text: String) -> [String] {
        let startIdx: String.Index = if let fm = MarkdownFenceScanner.frontmatter(in: text) {
            String.Index(utf16Offset: min(fm.range.location + fm.range.length, (text as NSString).length), in: text)
        } else { text.first == "\u{FEFF}" ? text.index(after: text.startIndex) : text.startIndex }
        var anchors: [String] = [], openFence: (ch: UInt8, count: Int)?
        var copy = text; copy.makeContiguousUTF8()
        let startOff = copy.utf8.distance(from: copy.startIndex, to: startIdx)
        copy.withUTF8 { buf in
            var pos = startOff
            while pos < buf.count {
                let (end, next) = nextHeadingLineBounds(in: buf, from: pos)
                if end > pos { processHeadingLine(buf[pos ..< end], openFence: &openFence, anchors: &anchors) }
                pos = next
            }
        }
        return anchors
    }

    private static func nextHeadingLineBounds(in buf: UnsafeBufferPointer<UInt8>, from start: Int) -> (Int, Int) {
        let len = buf.count
        for idx in start ..< len {
            let byte = buf[idx]
            if (0x0A ... 0x0D).contains(byte) {
                return (idx, idx + (byte == 0x0D && idx + 1 < len && buf[idx + 1] == 0x0A ? 2 : 1))
            }
            if byte == 0xC2, idx + 1 < len, buf[idx + 1] == 0x85 { return (idx, idx + 2) }
            if byte == 0xE2, idx + 2 < len, buf[idx + 1] == 0x80,
               buf[idx + 2] == 0xA8 || buf[idx + 2] == 0xA9 { return (idx, idx + 3) }
        }
        return (len, len)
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
        return rest.allSatisfy { $0 == "-" || $0 == "+" || ("1" ... "9").contains($0) }
            || rest.first?.isWhitespace == true || rest.contains("#")
    }

    private static func processHeadingLine(
        _ line: Slice<UnsafeBufferPointer<UInt8>>, openFence: inout (ch: UInt8, count: Int)?, anchors: inout [String]
    ) {
        if updateFence(&openFence, line: line) { return }
        guard line.first == 0x23 else { return }
        let afterHashes = line.firstIndex { $0 != 0x23 } ?? line.endIndex
        guard (1 ... 6).contains(afterHashes - line.startIndex), afterHashes < line.endIndex else { return }
        let after = line[afterHashes]
        if after < 0x80 {
            guard after == 0x20 || after == 0x09 else { return }
        } else if String(bytes: line[afterHashes...], encoding: .utf8)?.first?.isWhitespace != true { return }
        if let anchor = headingAnchorSlug(line[afterHashes...]) { anchors.append(anchor) }
    }

    private static func updateFence(
        _ fence: inout (ch: UInt8, count: Int)?, line: Slice<UnsafeBufferPointer<UInt8>>
    ) -> Bool {
        let pos = line.firstIndex { $0 != 0x20 && $0 != 0x09 } ?? line.endIndex
        if let cur = fence {
            let end = line[pos...].firstIndex { $0 != cur.ch } ?? line.endIndex
            if end - pos >= cur.count, line[end...].allSatisfy({ $0 == 0x20 || $0 == 0x09 }) { fence = nil }
            return true
        }
        guard pos < line.endIndex, line[pos] == 0x60 || line[pos] == 0x7E else { return false }
        let ch = line[pos], end = line[pos...].firstIndex { $0 != ch } ?? line.endIndex
        guard end - pos >= 3, ch == 0x7E || !line[end...].contains(0x60) else { return false }
        fence = (ch, end - pos); return true
    }

    private static func headingAnchorSlug(_ slice: Slice<UnsafeBufferPointer<UInt8>>) -> String? {
        if !slice.contains(where: { $0 >= 0x80 }) { return asciiHeadingSlug(slice) }
        guard let heading = String(bytes: slice, encoding: .utf8) else { return nil }
        var out = "#", prevSep = false
        for sc in heading.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(sc) {
                out.unicodeScalars.append(sc); prevSep = false
            } else if CharacterSet.whitespacesAndNewlines.contains(sc) || sc == "-" || sc == "_",
                      out.count > 1, !prevSep { out.append("-"); prevSep = true }
        }
        if out.hasSuffix("-") { out.removeLast() }
        return out.count > 1 ? out : nil
    }

    private static func asciiHeadingSlug(_ body: Slice<UnsafeBufferPointer<UInt8>>) -> String? {
        var out: [UInt8] = [0x23]; out.reserveCapacity(body.count + 1); var prevSep = false
        for byte in body {
            if (0x30 ... 0x39).contains(byte) || (0x61 ... 0x7A).contains(byte) {
                out.append(byte); prevSep = false
            } else if (0x41 ... 0x5A).contains(byte) {
                out.append(byte | 0x20); prevSep = false
            } else if byte == 0x20 || byte == 0x09 || byte == 0x2D || byte == 0x5F, out.count > 1, !prevSep {
                out.append(0x2D); prevSep = true
            }
        }
        if out.last == 0x2D { out.removeLast() }
        return out.count > 1 ? String(bytes: out, encoding: .utf8) : nil
    }
}
