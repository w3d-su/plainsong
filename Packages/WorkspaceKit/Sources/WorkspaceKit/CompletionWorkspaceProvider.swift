import Foundation
import MarkdownCore

public enum CompletionWorkspaceProviderError: Error, Equatable {
    case currentFileOutsideWorkspace
    case workspaceEntryEscapesRoot(String)
}

/// Completion metadata depending on the installed workspace capture and current file location.
public struct CompletionWorkspaceBase: Sendable, Equatable {
    public let currentFilePath: String
    public let currentFileKind: FileKind?
    public let markdownFilePaths: [String]
    public let imageFilePaths: [String]
    public let frontmatterKeys: [String]

    public init(
        currentFilePath: String,
        currentFileKind: FileKind?,
        markdownFilePaths: [String],
        imageFilePaths: [String],
        frontmatterKeys: [String]
    ) {
        self.currentFilePath = currentFilePath
        self.currentFileKind = currentFileKind
        self.markdownFilePaths = markdownFilePaths
        self.imageFilePaths = imageFilePaths
        self.frontmatterKeys = frontmatterKeys
    }
}

public struct CompletionWorkspaceProvider: Sendable {
    public init() {}

    public func workspace(
        rootURL: URL,
        currentFileURL: URL,
        currentText: String,
        snapshot: WorkspaceFileSnapshot
    ) throws -> CompletionWorkspace {
        let rootAuthority = try WorkspaceFileSystemRootAuthority(rootURL: rootURL)
        let currentFileLocation: WorkspaceFileSystemLocation
        do {
            currentFileLocation = try rootAuthority.canonicalizedLocation(forFileURL: currentFileURL)
        } catch {
            throw CompletionWorkspaceProviderError.currentFileOutsideWorkspace
        }
        return try workspace(
            rootAuthority: rootAuthority,
            currentFileLocation: currentFileLocation,
            currentText: currentText,
            snapshot: snapshot
        )
    }

    public func workspace(
        rootAuthority: WorkspaceFileSystemRootAuthority,
        currentFileLocation: WorkspaceFileSystemLocation,
        currentText: String,
        snapshot: WorkspaceFileSnapshot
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
        rootAuthority: WorkspaceFileSystemRootAuthority,
        currentFileLocation: WorkspaceFileSystemLocation,
        snapshot: WorkspaceFileSnapshot
    ) throws -> CompletionWorkspaceBase {
        guard currentFileLocation.rootAuthority == rootAuthority else {
            throw CompletionWorkspaceProviderError.currentFileOutsideWorkspace
        }
        let currentRelativePath = currentFileLocation.relativePath
        let markdownPaths = snapshot.entries
            .filter { $0.kind == .markdown || $0.kind == .mdx }
            .map(\.relativePath)
            .sorted(by: byteOrderedPath)
        let imagePaths = snapshot.entries
            .filter { $0.kind == .image }
            .map(\.relativePath)
            .sorted(by: byteOrderedPath)
        for relativePath in markdownPaths + imagePaths {
            guard (try? rootAuthority.location(relativePath: relativePath)) != nil else {
                throw CompletionWorkspaceProviderError.workspaceEntryEscapesRoot(relativePath)
            }
        }
        let frontmatterKeys = try siblingFrontmatterKeys(
            rootAuthority: rootAuthority,
            currentRelativePath: currentRelativePath,
            markdownPaths: markdownPaths
        )

        return CompletionWorkspaceBase(
            currentFilePath: currentRelativePath,
            currentFileKind: FileKind(url: currentFileLocation.fileURL),
            markdownFilePaths: markdownPaths,
            imageFilePaths: imagePaths,
            frontmatterKeys: frontmatterKeys
        )
    }

    public func workspace(base: CompletionWorkspaceBase, currentText: String) -> CompletionWorkspace {
        CompletionWorkspace(
            currentFilePath: base.currentFilePath,
            markdownFilePaths: base.markdownFilePaths,
            imageFilePaths: base.imageFilePaths,
            currentFileHeadingAnchors: headingAnchors(in: currentText),
            frontmatterKeys: base.frontmatterKeys,
            componentNames: base.currentFileKind == .mdx
                ? MDXImportParser.componentNames(in: currentText)
                : []
        )
    }

    public func workspace(
        rootURL: URL?,
        currentFileURL: URL?,
        currentText: String,
        tree: WorkspaceFileTree?
    ) throws -> CompletionWorkspace {
        guard let rootURL, let currentFileURL, let tree else {
            return CompletionWorkspace(
                currentFilePath: currentFileURL?.lastPathComponent,
                currentFileHeadingAnchors: headingAnchors(in: currentText),
                componentNames: currentFileURL
                    .flatMap(FileKind.init(url:)) == .mdx ? MDXImportParser.componentNames(in: currentText) : []
            )
        }
        return try workspace(
            rootURL: rootURL,
            currentFileURL: currentFileURL,
            currentText: currentText,
            snapshot: WorkspaceFileSnapshot(entries: snapshotEntries(in: tree.root))
        )
    }
}

extension CompletionWorkspaceProvider {
    static let siblingFrontmatterPrefixByteLimit = 32 * 1024
    private static let initialFrontmatterPeekBytes = 4 * 1024

    static func frontmatterPrefixText(at location: WorkspaceFileSystemLocation) -> String? {
        try? frontmatterPrefixTextThrowing(
            rootAuthority: location.rootAuthority,
            relativePath: location.relativePath
        )
    }

    static func frontmatterPrefixTextThrowing(
        rootAuthority: WorkspaceFileSystemRootAuthority,
        relativePath: String
    ) throws -> String? {
        guard hasSupportedMarkdownExtension(relativePath) else { return nil }
        let peek: WorkspaceAnchoredFileSystem.ReadResult
        do {
            peek = try WorkspaceAnchoredFileSystem.fastReadOnly(
                rootAuthority: rootAuthority,
                relativePath: relativePath,
                maximumByteCount: initialFrontmatterPeekBytes
            )
        } catch WorkspaceAnchoredFileSystemError.cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }

        // Fast-reject siblings without a leading `---` (optionally after UTF-8 BOM).
        guard startsWithYAMLFrontmatterOpener(peek.data) else { return nil }

        let read: WorkspaceAnchoredFileSystem.ReadResult
        if peek.metadata.byteCount > Int64(peek.data.count),
           let peekText = decodeCompletePrefix(peek.data, isTruncated: true),
           MarkdownFenceScanner.frontmatter(in: peekText) != nil
        {
            return peekText
        } else if peek.metadata.byteCount > Int64(peek.data.count) {
            do {
                read = try WorkspaceAnchoredFileSystem.fastReadOnly(
                    rootAuthority: rootAuthority,
                    relativePath: relativePath,
                    maximumByteCount: siblingFrontmatterPrefixByteLimit
                )
            } catch WorkspaceAnchoredFileSystemError.cancelled {
                throw CancellationError()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return nil
            }
        } else {
            read = peek
        }

        let isTruncated = read.metadata.byteCount > Int64(read.data.count)
        return decodeCompletePrefix(read.data, isTruncated: isTruncated)
    }

    static func completeLines(of text: String) -> String {
        guard let lastTerminator = text.utf8.lastIndex(where: { $0 == 0x0A || $0 == 0x0D }) else {
            return ""
        }
        return String(text.utf8[...lastTerminator]) ?? ""
    }

    static func frontmatterKeys(in text: String) -> [String] {
        guard let frontmatter = MarkdownFenceScanner.frontmatter(in: text), frontmatter.format == .yaml else {
            return []
        }

        var keys: [String] = []
        var blockScalarIndent: Int?
        let content = (text as NSString).substring(with: frontmatter.contentRange)
        for rawLine in content.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let indent = rawLine.prefix { $0 == " " || $0 == "\t" }.count
            if let scalarIndent = blockScalarIndent {
                if indent > scalarIndent { continue }
                blockScalarIndent = nil
            }
            guard !trimmed.hasPrefix("#") else { continue }
            // Skip YAML sequence items (`- value` or `- key: value`).
            if trimmed.hasPrefix("-"), trimmed.count == 1 || trimmed.dropFirst().first?.isWhitespace == true {
                continue
            }
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                keys.append(key)
            }
            let afterColon = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if isYAMLBlockScalarIndicator(afterColon) {
                blockScalarIndent = indent
            }
        }
        return keys
    }

    static func decodedUTF8Prefix(_ data: Data, mayEndInsideScalar: Bool) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        guard mayEndInsideScalar else { return nil }
        for dropped in 1 ... 3 where data.count > dropped {
            if let text = String(data: data.dropLast(dropped), encoding: .utf8) { return text }
        }
        return nil
    }

    private static func decodeCompletePrefix(_ data: Data, isTruncated: Bool) -> String? {
        guard let text = decodedUTF8Prefix(data, mayEndInsideScalar: isTruncated) else { return nil }
        return isTruncated ? completeLines(of: text) : text
    }

    private static func startsWithYAMLFrontmatterOpener(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var offset = 0
            if raw.count >= 3, raw[0] == 0xEF, raw[1] == 0xBB, raw[2] == 0xBF {
                offset = 3
            }
            guard raw.count >= offset + 3,
                  raw[offset] == 0x2D, raw[offset + 1] == 0x2D, raw[offset + 2] == 0x2D
            else { return false }
            let next = offset + 3
            guard next < raw.count else { return true }
            let byte = raw[next]
            return byte == 0x0A || byte == 0x0D || byte == 0x20 || byte == 0x09
        }
    }

    private static func isYAMLBlockScalarIndicator(_ value: String) -> Bool {
        guard let first = value.first, first == "|" || first == ">" else { return false }
        let rest = value.dropFirst()
        return rest.allSatisfy { $0 == "-" || $0 == "+" || ($0 >= "1" && $0 <= "9") }
            || rest.first?.isWhitespace == true
            || rest.contains("#")
    }

    private static func hasSupportedMarkdownExtension(_ path: String) -> Bool {
        let utf8 = path.utf8
        guard let dot = utf8.lastIndex(of: 0x2E) else { return false }
        let slash = utf8.lastIndex(of: 0x2F)
        if let slash, dot <= slash { return false }
        let afterDot = utf8.index(after: dot)
        guard afterDot < utf8.endIndex else { return false }
        return FileKind(fileExtension: String(path[afterDot...])) != nil
    }
}

private extension CompletionWorkspaceProvider {
    static let siblingFrontmatterReadLimit = 50

    func snapshotEntries(in node: WorkspaceFileNode) -> [WorkspaceFileSnapshot.Entry] {
        var entries: [WorkspaceFileSnapshot.Entry] = []
        for child in node.children {
            entries.append(WorkspaceFileSnapshot.Entry(
                relativePath: child.relativePath,
                kind: child.kind,
                identity: child.id,
                contentModificationDate: child.contentModificationDate
            ))
            entries.append(contentsOf: snapshotEntries(in: child))
        }
        return entries
    }

    func siblingFrontmatterKeys(
        rootAuthority: WorkspaceFileSystemRootAuthority,
        currentRelativePath: String,
        markdownPaths: [String]
    ) throws -> [String] {
        var keys: [String] = []
        var seen: Set<String> = []
        let currentPathKey = WorkspacePathByteKey(currentRelativePath)
        let siblingPaths = markdownPaths.lazy
            .filter { WorkspacePathByteKey($0) != currentPathKey }
            .prefix(Self.siblingFrontmatterReadLimit)

        try SecurityScopedAccess.withAccess(to: rootAuthority.securityScopedURL) {
            for relativePath in siblingPaths {
                try Task.checkCancellation()
                guard let text = try Self.frontmatterPrefixTextThrowing(
                    rootAuthority: rootAuthority,
                    relativePath: relativePath
                ) else { continue }
                for key in Self.frontmatterKeys(in: text) where seen.insert(key).inserted {
                    keys.append(key)
                }
            }
        }
        return keys
    }

    func byteOrderedPath(_ first: String, _ second: String) -> Bool {
        WorkspacePathByteKey(first) < WorkspacePathByteKey(second)
    }

    func headingAnchors(in text: String) -> [String] {
        let body: Substring
        if let frontmatter = MarkdownFenceScanner.frontmatter(in: text) {
            let nsText = text as NSString
            let endUTF16 = frontmatter.range.location + frontmatter.range.length
            let endIndex = String.Index(utf16Offset: min(endUTF16, nsText.length), in: text)
            body = text[endIndex...]
        } else if text.first == "\u{FEFF}" {
            body = text.dropFirst()
        } else {
            body = text[...]
        }

        var anchors: [String] = []
        var openFenceChar: Character?
        var openFenceCount = 0

        for rawLine in body.split(whereSeparator: \.isNewline) {
            let trimmedLeading = rawLine.drop { $0 == " " || $0 == "\t" }
            if let fence = openFenceChar {
                let count = trimmedLeading.prefix { $0 == fence }.count
                if count >= openFenceCount, trimmedLeading.dropFirst(count).allSatisfy({ $0 == " " || $0 == "\t" }) {
                    openFenceChar = nil
                    openFenceCount = 0
                }
                continue
            }
            if let first = trimmedLeading.first, first == "`" || first == "~" {
                let count = trimmedLeading.prefix { $0 == first }.count
                if count >= 3 {
                    let info = trimmedLeading.dropFirst(count)
                    if first == "~" || !info.contains("`") {
                        openFenceChar = first
                        openFenceCount = count
                        continue
                    }
                }
            }

            let line = String(rawLine)
            let markerCount = line.prefix { $0 == "#" }.count
            guard (1 ... 6).contains(markerCount),
                  line.dropFirst(markerCount).first?.isWhitespace == true
            else { continue }

            let heading = line.dropFirst(markerCount).trimmingCharacters(in: .whitespaces)
            let anchor = slug(for: heading)
            if !anchor.isEmpty {
                anchors.append("#\(anchor)")
            }
        }
        return anchors
    }

    func slug(for heading: String) -> String {
        var result = ""
        var previousWasSeparator = false
        for scalar in heading.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                result.unicodeScalars.append(scalar)
                previousWasSeparator = false
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar) || scalar == "-" || scalar == "_" {
                if !result.isEmpty, !previousWasSeparator {
                    result.append("-")
                    previousWasSeparator = true
                }
            }
        }
        while result.hasSuffix("-") {
            result.removeLast()
        }
        return result
    }
}
