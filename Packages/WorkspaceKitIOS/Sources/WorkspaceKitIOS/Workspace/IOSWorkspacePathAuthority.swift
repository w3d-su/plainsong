import Darwin
import Foundation
import MarkdownCore
import UniformTypeIdentifiers
import WorkspaceCore

enum IOSWorkspacePathAuthority {
    static func lastComponent(_ path: String) -> String {
        path.lastPathSeparatorIndex.map { String(path[path.utf8.index(after: $0)...]) } ?? path
    }

    static func pathBytes(_ url: URL) -> [UInt8] {
        Array(url.path(percentEncoded: false).utf8)
    }

    static func resolvedDirectory(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    static func childURL(root: URL, relative: String) -> URL {
        fileURL(path: joined(root: root, relativePath: relative))
    }

    static func fileURL(path: String) -> URL {
        var comps = URLComponents(); comps.scheme = "file"
        comps.path = path.hasLeadingPathSeparator ? path : "/" + path
        return comps.url ?? URL(fileURLWithPath: path)
    }

    static func sameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        guard lhs.isFileURL, rhs.isFileURL else { return false }
        let strip: (String) -> Substring = { pth in
            (["/private/var", "/private/tmp", "/private/etc"].contains { pth == $0 || pth.hasPrefix($0 + "/") })
                ? pth.dropFirst(8) : pth[...]
        }
        let left = pathWithoutTrailingSlash(lhs), right = pathWithoutTrailingSlash(rhs)
        return left.utf8.elementsEqual(right.utf8) || strip(left).utf8.elementsEqual(strip(right).utf8)
    }

    static func joined(root: URL, relativePath: String) -> String {
        let base = root.path(percentEncoded: false)
        return base.hasTrailingPathSeparator ? base + relativePath : "\(base)/\(relativePath)"
    }

    static func pathWithoutTrailingSlash(_ url: URL) -> String {
        let path = url.path(percentEncoded: false), utf8 = path.utf8; var end = utf8.endIndex
        while utf8.distance(from: utf8.startIndex, to: end) > 1, utf8[utf8.index(before: end)] == 0x2F {
            end = utf8.index(before: end)
        }
        return String(path[..<end])
    }

    static func childTail(rootBytes: [UInt8], fileBytes: [UInt8]) -> ArraySlice<UInt8>? {
        if rootBytes == [0x2F] { return (fileBytes.count > 1 && fileBytes[0] == 0x2F) ? fileBytes.dropFirst() : nil }
        guard fileBytes.count > rootBytes.count + 1, fileBytes.prefix(rootBytes.count).elementsEqual(rootBytes),
              fileBytes[rootBytes.count] == 0x2F else { return nil }
        return fileBytes.dropFirst(rootBytes.count + 1)
    }

    static func relativeSpelling(root: URL, file: URL) -> String? {
        guard let tail = childTail(rootBytes: Array(pathWithoutTrailingSlash(root).utf8), fileBytes: pathBytes(file)),
              let rem = String(bytes: tail, encoding: .utf8),
              WorkspaceRelativePath(spelling: rem) != nil else { return nil }
        return rem
    }

    static func relativeSpelling(root: URL, resolvedRoot: URL, file: URL) -> String? {
        let path = pathWithoutTrailingSlash(file), trimmed = fileURL(path: path)
        if let rel = relativeSpelling(root: root, file: trimmed) ??
            relativeSpelling(root: resolvedRoot, file: trimmed)
        {
            return rel
        }
        guard let slash = path.lastPathSeparatorIndex, slash != path.startIndex else { return nil }
        let leaf = String(path[path.utf8.index(after: slash)...]); guard !leaf.isEmpty else { return nil }
        let parent = resolvedDirectory(fileURL(path: String(path[..<slash])))
        return relativeSpelling(root: resolvedRoot, file: childURL(root: parent, relative: leaf))
    }

    static func directoryContains(root: URL, file: URL, relativePath: String) -> Bool {
        root.isFileURL && file.isFileURL && WorkspaceRelativePath(spelling: relativePath) != nil
            && joined(root: root, relativePath: relativePath).utf8.elementsEqual(file.path(percentEncoded: false).utf8)
    }

    static func isHiddenSpelling(_ relativePath: String) -> Bool {
        relativePath.splitOnPathSeparator(omittingEmptySubsequences: false).contains { $0.utf8.first == 0x2E }
    }

    static func normalizedAssetDirectory(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return isSafeLeafComponent(trimmed) ? trimmed : "assets"
    }

    static func assetPaths(
        documentRelativePath: String, preferredFilename: String, operationID: UUID, assetFolder: String = "assets"
    ) -> (rootRelative: String, markdownRelative: String)? {
        uniquedAssetPaths(documentRelativePath: documentRelativePath, preferredFilename: preferredFilename,
                          operationID: operationID, exists: { _ in false }, assetFolder: assetFolder)
    }

    static func uniquedAssetPaths(
        documentRelativePath docRel: String, preferredFilename: String, operationID: UUID,
        exists: (String) -> Bool, assetFolder: String = "assets"
    ) -> (rootRelative: String, markdownRelative: String)? {
        guard WorkspaceRelativePath(spelling: docRel) != nil,
              let leaf = assetLeafName(preferredFilename) else { return nil }
        let folder = normalizedAssetDirectory(assetFolder)
        let parent = docRel.lastPathSeparatorIndex.map { String(docRel[..<$0]) } ?? ""
        let dir = parent.isEmpty ? folder : "\(parent)/\(folder)", initial = "\(dir)/\(leaf)"
        if initial != docRel, !exists(initial) { return (initial, "\(folder)/\(leaf)") }
        guard exists(initial) else { return nil }
        let nsName = leaf as NSString, ext = nsName.pathExtension, base = nsName.deletingPathExtension
        let tok = String(operationID.uuidString.prefix(8))
        let name = ext.isEmpty ? "\(base)-\(tok)" : "\(base)-\(tok).\(ext)", rootRel = "\(dir)/\(name)"
        guard name.utf8.count <= 255, !exists(rootRel), rootRel != docRel else { return nil }
        return (rootRel, "\(folder)/\(name)")
    }

    static func assetLeafName(_ preferredFilename: String) -> String? {
        guard isSafeLeafComponent(preferredFilename) else { return nil }
        return ["md", "markdown", "mdx"].contains((preferredFilename as NSString).pathExtension.lowercased())
            ? nil : preferredFilename
    }

    static func isValidImageContentType(_ type: String) -> Bool {
        guard !type.isEmpty, type.utf8.count <= 128, !hasBadScalar(type, space: true) else { return false }
        if type.lowercased().hasPrefix("image/"), type.count > 6 { return true }
        return UTType(type)?.conforms(to: .image) == true || UTType(mimeType: type)?.conforms(to: .image) == true
    }

    private static func hasBadScalar(_ value: String, space: Bool) -> Bool {
        value.unicodeScalars.contains {
            (space ? $0.value <= 0x20 : $0.value < 0x20) || (0x7F ... 0x9F).contains($0.value)
                || $0.properties.isBidiControl
        }
    }

    private static func isSafeLeafComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && value.utf8.first != 0x2E && !value.containsPathSeparator
            && !value.utf8.contains(0x5C) && !value.utf8.contains(0) && value.utf8.count <= 255
            && !hasBadScalar(value, space: false)
    }
}

public enum IOSAssetDirectory {
    public static func normalized(_ name: String) -> String {
        PathAuth.normalizedAssetDirectory(name)
    }
}

enum IOSWorkspaceRootAuthority {
    static func proveExisting(_ url: URL, root: URL? = nil, rootReal: String? = nil) throws -> URL {
        let base = try rootReal ?? realPath(root!), fileReal = try realPath(url)
        guard isInside(root: base, path: fileReal) else { throw WSErr.outsideGrant }
        return PathAuth.fileURL(path: fileReal)
    }

    static func proveNewLeaf(_ url: URL, root: URL) throws -> URL {
        let name = url.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.containsPathSeparator, !name.utf8.contains(0)
        else { throw WSErr.invalidPath }
        let rootReal = try realPath(root), parentReal = try realPath(url.deletingLastPathComponent())
        let leafReal = parentReal.hasTrailingPathSeparator ? parentReal + name : "\(parentReal)/\(name)"
        guard isInside(root: rootReal, path: parentReal), isInside(root: rootReal, path: leafReal)
        else { throw WSErr.outsideGrant }
        return PathAuth.fileURL(path: leafReal)
    }

    static func isInside(root: String, path: String) -> Bool {
        let rootBytes = Array(root.utf8), pathBytes = Array(path.utf8)
        return pathBytes == rootBytes || PathAuth.childTail(rootBytes: rootBytes, fileBytes: pathBytes) != nil
    }

    static func realPath(_ url: URL) throws -> String {
        guard let cPath = url.path(percentEncoded: false).cString(using: .utf8) else { throw WSErr.invalidPath }
        guard let resolved = realpath(cPath, nil) else {
            if errno == ENOENT || errno == ENOTDIR { throw WSErr.notFound }
            throw (errno == EACCES || errno == EPERM) ? WSErr.permissionDenied : WSErr.outsideGrant
        }
        defer { free(resolved) }; return String(cString: resolved)
    }
}

enum IOSWorkspaceScanPruning {
    static func skipsDirectory(_ relativePath: String, includesHiddenEntries: Bool) -> Bool {
        !includesHiddenEntries && relativePath.splitOnPathSeparator().last?.utf8.first == 0x2E
    }
}

enum IOSWorkspaceTreeBuilder {
    static func previousIDs(from snapshot: IOSWorkspaceSnapshot?) -> [WorkspacePathByteKey: UUID] {
        var ids: [WorkspacePathByteKey: UUID] = [:], pending = snapshot?.entries ?? []
        while let entry = pending.popLast() {
            ids[WorkspacePathByteKey(entry.location.relativePath)] = entry.id
            pending.append(contentsOf: entry.children)
        }
        return ids
    }

    static func makeSnapshot(_ ctx: Adm, items: [FileItem], requestID: UUID) -> IOSWorkspaceSnapshot {
        var byParent: [WorkspacePathByteKey: [(FileItem, IOSWorkspaceEntry.Kind)]] = [:]
        for item in items {
            let rel = item.relativePath
            guard !item.isSymlink, ctx.hidden || !PathAuth.isHiddenSpelling(rel),
                  WorkspaceRelativePath(spelling: rel) != nil else { continue }
            let entryKind = kind(item); guard entryKind != .other else { continue }
            let parent = rel.lastPathSeparatorIndex.map { String(rel[..<$0]) } ?? ""
            byParent[WorkspacePathByteKey(parent), default: []].append((item, entryKind))
        }
        func nest(_ parent: String) -> [IOSWorkspaceEntry] {
            (byParent[WorkspacePathByteKey(parent)] ?? [])
                .sorted { WorkspacePathOrder.isBefore($0.0.relativePath, $1.0.relativePath) }
                .map { makeEntry(ctx, $0.0, $0.0.relativePath, $0.1, $0.0.isDirectory ? nest($0.0.relativePath) : []) }
        }
        return .init(workspaceID: ctx.ticket.wid, accessGeneration: ctx.ticket.gen,
                     requestID: requestID, entries: nest(""))
    }

    static func makeEntry(
        _ ctx: Adm, _ item: FileItem, _ rel: String, _ kind: IOSWorkspaceEntry.Kind, _ children: [IOSWorkspaceEntry]
    ) -> IOSWorkspaceEntry {
        let loc = FileLoc.make(ctx.ticket.wid, gen: ctx.ticket.gen, rel: rel, url: item.url, id: item.providerIdentity)
        return .init(id: ctx.prevIDs[WorkspacePathByteKey(rel)] ?? UUID(),
                     location: loc, kind: kind, availability: item.availability, children: children)
    }

    static func kind(_ item: FileItem) -> IOSWorkspaceEntry.Kind {
        [.directory: .directory, .markdown: .document(.markdown), .mdx: .document(.mdx), .image: .image][
            WorkspaceFileKind(url: item.url, isDirectory: item.isDirectory)
        ] ?? .other
    }
}
