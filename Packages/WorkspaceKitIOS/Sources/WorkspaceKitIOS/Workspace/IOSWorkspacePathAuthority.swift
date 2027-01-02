import Darwin
import Foundation
import MarkdownCore
import UniformTypeIdentifiers
import WorkspaceCore

enum IOSWorkspacePathAuthority {
    static func lastComponent(_ path: String) -> String {
        guard let slash = path.lastPathSeparatorIndex else { return path }
        return String(path[path.utf8.index(after: slash)...])
    }

    static func parentSpelling(_ relativePath: String) -> String {
        guard let slash = relativePath.lastPathSeparatorIndex else { return "" }
        return String(relativePath[..<slash])
    }

    static func childSpelling(parent: String, name: String) -> String {
        parent.isEmpty ? name : parent + "/" + name
    }

    static func pathBytes(_ url: URL) -> [UInt8] {
        Array(url.path(percentEncoded: false).utf8)
    }

    /// `URL(fileURLWithPath:)` can NFC-normalize. This keeps the exact UTF-8 spelling.
    static func fileURL(path: String) -> URL {
        var components = URLComponents()
        components.scheme = "file"
        components.path = path.hasLeadingPathSeparator ? path : "/" + path
        return components.url ?? URL(fileURLWithPath: path)
    }

    static func sameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        guard lhs.isFileURL, rhs.isFileURL else { return false }
        let left = pathWithoutTrailingSlash(lhs)
        let right = pathWithoutTrailingSlash(rhs)
        if left.utf8.elementsEqual(right.utf8) { return true }
        return stripDarwinPrivatePrefix(left).utf8.elementsEqual(stripDarwinPrivatePrefix(right).utf8)
    }

    static func joined(root: URL, relativePath: String) -> String {
        var rootPath = root.path(percentEncoded: false)
        if !rootPath.hasTrailingPathSeparator { rootPath.append("/") }
        rootPath.append(relativePath)
        return rootPath
    }

    /// `url`'s path without trailing slashes. A folder URL from the document picker or a
    /// file presenter spells its path with one; the same folder built from a path does not.
    static func pathWithoutTrailingSlash(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        let utf8 = path.utf8
        var end = utf8.endIndex
        while utf8.distance(from: utf8.startIndex, to: end) > 1 {
            let prev = utf8.index(before: end)
            guard utf8[prev] == 0x2F else { break }
            end = prev
        }
        return String(path[..<end])
    }

    /// `file`'s spelling below `root`, or nil when it is not below it. The root may
    /// end in a slash. The file may not: a preview read names a file, never a folder.
    static func relativeSpelling(root: URL, file: URL) -> String? {
        let rootBytes = Array(pathWithoutTrailingSlash(root).utf8)
        let fileBytes = pathBytes(file)
        let tail: ArraySlice<UInt8>
        if rootBytes == [0x2F] {
            guard fileBytes.count > 1, fileBytes[0] == 0x2F else { return nil }
            tail = fileBytes.dropFirst()
        } else {
            guard fileBytes.count > rootBytes.count + 1,
                  fileBytes.prefix(rootBytes.count).elementsEqual(rootBytes),
                  fileBytes[rootBytes.count] == 0x2F
            else { return nil }
            tail = fileBytes.dropFirst(rootBytes.count + 1)
        }
        guard let remainder = String(bytes: tail, encoding: .utf8),
              WorkspaceRelativePath(spelling: remainder) != nil
        else { return nil }
        return remainder
    }

    /// `url` with its symlinks resolved, as PreviewKit's `AssetURLResolver` resolves its
    /// root. On a device this drops the leading `/private` that a picker URL keeps.
    static func resolvedDirectory(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// `relativeSpelling(root:file:)` for a `file` whose prefix may be spelled through a
    /// symlink: `/var/mobile/…` against a picker root under `/private/var/mobile/…`, or
    /// the reverse. `resolvedRoot` is `resolvedDirectory(root)`. Only the file's parent
    /// is resolved, so a leaf that was just deleted or moved away still maps. A folder
    /// callback (`…/notes/`) maps without its trailing slash. This touches the file
    /// system; keep it off the main actor.
    static func relativeSpelling(root: URL, resolvedRoot: URL, file: URL) -> String? {
        let path = pathWithoutTrailingSlash(file)
        let trimmed = fileURL(path: path)
        if let relative = relativeSpelling(root: root, file: trimmed)
            ?? relativeSpelling(root: resolvedRoot, file: trimmed)
        {
            return relative
        }
        guard let slash = path.lastPathSeparatorIndex, slash != path.startIndex else { return nil }
        let leaf = String(path[path.utf8.index(after: slash)...])
        guard !leaf.isEmpty else { return nil }
        let parent = resolvedDirectory(fileURL(path: String(path[..<slash])))
        return relativeSpelling(root: resolvedRoot, file: fileURL(path: joined(root: parent, relativePath: leaf)))
    }

    static func directoryContains(root: URL, file: URL, relativePath: String) -> Bool {
        guard root.isFileURL, file.isFileURL, WorkspaceRelativePath(spelling: relativePath) != nil else {
            return false
        }
        return joined(root: root, relativePath: relativePath).utf8.elementsEqual(file.path(percentEncoded: false).utf8)
    }

    static func isHiddenSpelling(_ relativePath: String) -> Bool {
        relativePath.splitOnPathSeparator(omittingEmptySubsequences: false).contains { $0.utf8.first == 0x2E }
    }

    /// One path component beside the document. Traversal, hidden names, control and
    /// bidirectional-formatting characters (which can disguise a name), names longer than
    /// NAME_MAX (255 UTF-8 bytes), and empty input stay on the default `assets` folder.
    /// Unlike the Mac `images/posts` form, iOS takes one folder name, not a path.
    static func normalizedAssetDirectory(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return isSafeLeafComponent(trimmed) ? trimmed : "assets"
    }

    /// Document-parent-relative asset leaf. This never climbs to the grant parent.
    static func assetPaths(
        documentRelativePath: String, preferredFilename: String,
        operationID: UUID, assetFolder: String = "assets"
    ) -> (rootRelative: String, markdownRelative: String)? {
        guard WorkspaceRelativePath(spelling: documentRelativePath) != nil,
              let leaf = assetLeafName(preferredFilename)
        else { return nil }
        let folder = normalizedAssetDirectory(assetFolder)
        let directory = childSpelling(parent: parentSpelling(documentRelativePath), name: folder)
        let rootRelative = childSpelling(parent: directory, name: leaf)
        guard rootRelative != documentRelativePath else { return nil }
        _ = operationID
        return (rootRelative, childSpelling(parent: folder, name: leaf))
    }

    static func uniquedAssetPaths(
        documentRelativePath: String, preferredFilename: String,
        operationID: UUID, exists: (String) -> Bool, assetFolder: String = "assets"
    ) -> (rootRelative: String, markdownRelative: String)? {
        let folder = normalizedAssetDirectory(assetFolder)
        guard var paths = assetPaths(
            documentRelativePath: documentRelativePath, preferredFilename: preferredFilename,
            operationID: operationID, assetFolder: folder
        ) else { return nil }
        if !exists(paths.rootRelative) { return paths }
        let token = String(operationID.uuidString.prefix(8))
        let name = uniqueName(assetLeafName(preferredFilename) ?? preferredFilename, token: token)
        guard name.utf8.count <= 255 else { return nil }
        let directory = childSpelling(parent: parentSpelling(documentRelativePath), name: folder)
        paths.rootRelative = childSpelling(parent: directory, name: name)
        paths.markdownRelative = childSpelling(parent: folder, name: name)
        return (exists(paths.rootRelative) || paths.rootRelative == documentRelativePath) ? nil : paths
    }

    static func assetLeafName(_ preferredFilename: String) -> String? {
        guard isSafeLeafComponent(preferredFilename) else { return nil }
        let ext = (preferredFilename as NSString).pathExtension.lowercased()
        return (ext == "md" || ext == "markdown" || ext == "mdx") ? nil : preferredFilename
    }

    static func isValidImageContentType(_ contentType: String) -> Bool {
        guard !contentType.isEmpty, contentType.utf8.count <= 128,
              !contentType.unicodeScalars.contains(where: {
                  $0.value <= 0x20 || (0x7F ... 0x9F).contains($0.value) || $0.properties.isBidiControl
              })
        else { return false }
        let lower = contentType.lowercased()
        if lower.hasPrefix("image/"), lower.count > "image/".count { return true }
        return UTType(contentType)?.conforms(to: .image) == true
            || UTType(mimeType: contentType)?.conforms(to: .image) == true
    }

    private static func isSafeLeafComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && value.utf8.first != 0x2E
            && !value.containsPathSeparator && !value.utf8.contains(0x5C) && !value.utf8.contains(0)
            && value.utf8.count <= 255
            && !value.unicodeScalars.contains {
                $0.value < 0x20 || (0x7F ... 0x9F).contains($0.value) || $0.properties.isBidiControl
            }
    }

    private static func uniqueName(_ name: String, token: String) -> String {
        let nsName = name as NSString
        let ext = nsName.pathExtension
        let base = nsName.deletingPathExtension
        return ext.isEmpty ? "\(base)-\(token)" : "\(base)-\(token).\(ext)"
    }

    private static func stripDarwinPrivatePrefix(_ path: String) -> Substring {
        for prefix in ["/private/var/", "/private/tmp/", "/private/etc/"] where path.hasPrefix(prefix) {
            return path.dropFirst("/private".count)
        }
        return (path == "/private/var" || path == "/private/tmp" || path == "/private/etc")
            ? path.dropFirst("/private".count) : path[...]
    }
}

/// The image-folder name settings may store. Anything that could leave the
/// document's parent is replaced with `assets`.
public enum IOSAssetDirectory {
    public static func normalized(_ name: String) -> String {
        IOSWorkspacePathAuthority.normalizedAssetDirectory(name)
    }
}

/// Proves a coordinated URL still belongs to the grant root. Literal prefix checks are not authority.
enum IOSWorkspaceRootAuthority {
    static func proveExisting(_ url: URL, root: URL) throws -> URL {
        try proveExisting(url, rootReal: realPath(root))
    }

    static func proveExisting(_ url: URL, rootReal: String) throws -> URL {
        let fileReal = try realPath(url)
        guard isInside(root: rootReal, path: fileReal) else { throw IOSWorkspaceFailure.outsideGrant }
        return IOSWorkspacePathAuthority.fileURL(path: fileReal)
    }

    /// The leaf does not exist yet. Prove its parent, then the leaf name joined to that real parent.
    static func proveNewLeaf(_ url: URL, root: URL) throws -> URL {
        let name = url.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..",
              !name.containsPathSeparator, !name.utf8.contains(0)
        else { throw IOSWorkspaceFailure.invalidPath }
        let rootReal = try realPath(root)
        let parentReal = try realPath(url.deletingLastPathComponent())
        let leafReal = parentReal.hasTrailingPathSeparator ? parentReal + name : parentReal + "/" + name
        guard isInside(root: rootReal, path: parentReal), isInside(root: rootReal, path: leafReal) else {
            throw IOSWorkspaceFailure.outsideGrant
        }
        return IOSWorkspacePathAuthority.fileURL(path: leafReal)
    }

    static func isInside(root: String, path: String) -> Bool {
        let rootBytes = Array(root.utf8)
        let pathBytes = Array(path.utf8)
        if pathBytes == rootBytes { return true }
        if rootBytes == [0x2F] { return pathBytes.first == 0x2F }
        return pathBytes.count > rootBytes.count
            && pathBytes.prefix(rootBytes.count).elementsEqual(rootBytes)
            && pathBytes[rootBytes.count] == 0x2F
    }

    static func realPath(_ url: URL) throws -> String {
        guard let cPath = url.path(percentEncoded: false).cString(using: .utf8) else {
            throw IOSWorkspaceFailure.invalidPath
        }
        guard let resolved = realpath(cPath, nil) else {
            switch errno {
            case ENOENT, ENOTDIR: throw IOSWorkspaceFailure.notFound
            case EACCES, EPERM: throw IOSWorkspaceFailure.permissionDenied
            default: throw IOSWorkspaceFailure.outsideGrant
            }
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// Directories the workspace scan does not descend into.
enum IOSWorkspaceScanPruning {
    /// A hidden directory is never shown unless hidden entries are on, so listing it is wasted
    /// work. That covers `.git`, `.build`, `.next` and `.astro`. Visible generated folders
    /// (`node_modules`, `build`, `dist`) are still listed: iOS has no "Show all files" toggle
    /// and no retained chain to an open document, so pruning them would hide files for good.
    static func skipsDirectory(_ relativePath: String, includesHiddenEntries: Bool) -> Bool {
        guard !includesHiddenEntries, let name = relativePath.splitOnPathSeparator().last else { return false }
        return name.utf8.first == 0x2E
    }
}

/// Off-main single-pass snapshot tree builder with ASCII fast-path sorting.
enum IOSWorkspaceTreeBuilder {
    private struct PreparedItem {
        let item: IOSWorkspaceFileItem
        let kind: IOSWorkspaceEntry.Kind
        let location: IOSFileLocation
        let sortKey: SiblingSortKey
    }

    private struct SiblingSortKey {
        let path: String
        let ascii: String?

        init(path: String, siblingName: String, parent: String) {
            self.path = path
            let prefixBytes = parent.isEmpty ? 0 : parent.utf8.count + 1
            var name = siblingName
            ascii = path.utf8.count == prefixBytes + name.utf8.count ? name.withUTF8(Self.asciiKey) : nil
        }

        func isBefore(_ other: Self) -> Bool {
            guard let ascii, let otherASCII = other.ascii else {
                return WorkspacePathOrder.isBefore(path, other.path)
            }
            return ascii == otherASCII ? path.utf8.lexicographicallyPrecedes(other.path.utf8) : ascii < otherASCII
        }

        private static func asciiKey(_ bytes: UnsafeBufferPointer<UInt8>) -> String? {
            var key: [UInt8] = []
            key.reserveCapacity(bytes.count)
            var idx = 0
            while idx < bytes.count {
                let byte = bytes[idx]
                guard byte < 128 else { return nil }
                if (48 ... 57).contains(byte) {
                    let start = idx
                    repeat {
                        idx += 1
                    } while idx < bytes.count && (48 ... 57).contains(bytes[idx])
                    guard idx - start <= 9 else {
                        return nil
                    }
                    let sig = bytes[start ..< idx].drop(while: { $0 == 48 })
                    key.append(48)
                    key.append(UInt8(sig.count))
                    key.append(contentsOf: sig)
                } else {
                    key.append((65 ... 90).contains(byte) ? byte + 32 : byte)
                    idx += 1
                }
            }
            return String(bytes: key, encoding: .utf8)
        }
    }

    /// Entry IDs of the last published tree by byte-exact path. A refresh keeps the ID of every
    /// path that is still there, so selection, expansion and the search read cache survive it.
    static func previousIDs(from snapshot: IOSWorkspaceSnapshot?) -> [WorkspacePathByteKey: UUID] {
        var ids: [WorkspacePathByteKey: UUID] = [:]
        var pending = snapshot?.entries ?? []
        while let entry = pending.popLast() {
            ids[WorkspacePathByteKey(entry.location.relativePath)] = entry.id
            pending.append(contentsOf: entry.children)
        }
        return ids
    }

    static func makeSnapshot(
        context: IOSDetachedAdmission, items: [IOSWorkspaceFileItem], requestID: UUID
    ) -> IOSWorkspaceSnapshot {
        var byParent: [WorkspacePathByteKey: [PreparedItem]] = [:]
        for item in items {
            guard !item.isSymlink,
                  context.includesHiddenEntries || !IOSWorkspacePathAuthority.isHiddenSpelling(item.relativePath),
                  WorkspaceRelativePath(spelling: item.relativePath) != nil
            else { continue }
            let entryKind = kind(for: item)
            guard entryKind != .other else { continue }
            let parent = IOSWorkspacePathAuthority.parentSpelling(item.relativePath)
            let name = IOSWorkspacePathAuthority.lastComponent(item.relativePath)
            let loc = IOSFileLocation(
                workspaceID: context.ticket.workspaceID, accessGeneration: context.ticket.generation,
                relativePath: item.relativePath, fileURL: item.url,
                resourceID: item.providerIdentity.map { IOSWorkspaceResourceIdentity(rawValue: $0) }
            )
            byParent[WorkspacePathByteKey(parent), default: []].append(
                PreparedItem(
                    item: item, kind: entryKind, location: loc,
                    sortKey: SiblingSortKey(path: item.relativePath, siblingName: name, parent: parent)
                )
            )
        }
        let entries = nest(byParent, parent: "", previousIDs: context.previousIDs)
        return IOSWorkspaceSnapshot(
            workspaceID: context.ticket.workspaceID, accessGeneration: context.ticket.generation,
            requestID: requestID, entries: entries
        )
    }

    static func singleFileEntry(context: IOSDetachedAdmission, item: IOSWorkspaceFileItem) -> IOSWorkspaceEntry? {
        let relative = item.relativePath.isEmpty ? context.displayName : item.relativePath
        guard WorkspaceRelativePath(spelling: relative) != nil else { return nil }
        let loc = IOSFileLocation(
            workspaceID: context.ticket.workspaceID, accessGeneration: context.ticket.generation,
            relativePath: relative, fileURL: item.url,
            resourceID: item.providerIdentity.map { IOSWorkspaceResourceIdentity(rawValue: $0) }
        )
        return IOSWorkspaceEntry(
            id: context.previousIDs[WorkspacePathByteKey(relative)] ?? UUID(),
            location: loc, kind: kind(for: item), availability: item.availability, children: []
        )
    }

    private static func nest(
        _ byParent: [WorkspacePathByteKey: [PreparedItem]],
        parent: String, previousIDs: [WorkspacePathByteKey: UUID]
    ) -> [IOSWorkspaceEntry] {
        let sorted = (byParent[WorkspacePathByteKey(parent)] ?? []).sorted { $0.sortKey.isBefore($1.sortKey) }
        return sorted.map { prepared in
            let nested = prepared.item.isDirectory
                ? nest(byParent, parent: prepared.item.relativePath, previousIDs: previousIDs) : []
            return IOSWorkspaceEntry(
                id: previousIDs[WorkspacePathByteKey(prepared.item.relativePath)] ?? UUID(),
                location: prepared.location, kind: prepared.kind,
                availability: prepared.item.availability, children: nested
            )
        }
    }

    private static func kind(for item: IOSWorkspaceFileItem) -> IOSWorkspaceEntry.Kind {
        if item.isDirectory { return .directory }
        return switch WorkspaceFileKind(url: item.url, isDirectory: false) {
        case .directory: .directory
        case .markdown: .document(.markdown)
        case .mdx: .document(.mdx)
        case .image: .image
        case .other: .other
        }
    }
}
