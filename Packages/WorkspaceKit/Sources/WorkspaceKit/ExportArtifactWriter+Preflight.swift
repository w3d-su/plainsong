import Darwin
import Foundation
import WorkspaceCore

/// The literal panel URL split without Foundation path normalization.
struct ExportArtifactSelection {
    let destinationURL: URL
    let parentPath: String
    let leaf: String
    /// The exact selected path: the literal parent spelling joined with the literal leaf.
    var leafPath: String {
        parentPath == "/" ? "/\(leaf)" : "\(parentPath)/\(leaf)"
    }

    var leafURL: URL {
        WorkspaceLiteralFileURL.fileURL(path: leafPath, isDirectory: false)
    }

    var parentURL: URL {
        WorkspaceLiteralFileURL.fileURL(path: parentPath, isDirectory: true)
    }

    /// `kind == nil` parses a destination for ownership inspection without an extension policy.
    static func parse(_ url: URL, kind: ExportArtifactKind?) -> Result<Self, ExportArtifactFailure> {
        guard url.isFileURL, !url.hasDirectoryPath, let path = try? WorkspaceLiteralFileURL.absolutePath(of: url) else {
            return .failure(.invalidDestinationURL)
        }
        let comps = path.splitOnPathSeparator(omittingEmptySubsequences: true)
        guard let leaf = comps.last, !comps.contains(where: { $0 == "." || $0 == ".." }) else {
            return .failure(.invalidDestinationURL)
        }
        if let kind, !hasAllowedExtension(String(leaf), kind: kind) { return .failure(.unsupportedExtension) }
        return .success(Self(
            destinationURL: url,
            parentPath: "/" + comps.dropLast().joined(separator: "/"),
            leaf: String(leaf)
        ))
    }

    /// Requires a non-empty base name and an ASCII extension from the kind's allowlist.
    static func hasAllowedExtension(_ leaf: String, kind: ExportArtifactKind) -> Bool {
        let bytes = Array(leaf.utf8)
        guard let dot = bytes.lastIndex(of: 0x2E), dot > 0, dot < bytes.count - 1 else { return false }
        var ext: [UInt8] = []
        for byte in bytes[(dot + 1)...] {
            switch byte {
            case 0x41 ... 0x5A: ext.append(byte + 0x20)
            case 0x61 ... 0x7A, 0x30 ... 0x39: ext.append(byte)
            default: return false
            }
        }
        return kind.allowedExtensions.contains { $0.utf8.elementsEqual(ext) }
    }
}

/// One no-follow proof of the selected leaf and its parent path, taken by path only.
struct ExportArtifactLeafProof {
    let state: WorkspaceNoFollowFileTargetState
    let parentIdentity: WorkspaceFileSystemIdentity
    /// The existing leaf's `fstatat` result (mode, size, device); `nil` for a new leaf.
    let leafStatus: stat?
}

extension ExportArtifactWriter {
    /// Proves the leaf and derives the ownership inspection value. Runs inside the caller's
    /// security scope for the exact panel URL; never starts access on, opens, or enumerates the
    /// parent directory.
    static func inspect(
        _ sel: ExportArtifactSelection, hooks: ExportArtifactWriterHooks
    ) -> Result<(proof: ExportArtifactLeafProof, inspection: ExportArtifactLeafInspection), ExportArtifactFailure> {
        proveLeaf(sel, hooks: hooks).flatMap { proof in
            guard let cs = (try? sel.parentURL.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
                .volumeSupportsCaseSensitiveNames
            else { return .failure(.parentAuthorityUnavailable) }
            let info = ExportArtifactLeafInspection(
                state: proof.state, canonicalLeafURL: sel.leafURL,
                parentIdentity: proof.parentIdentity, volumeIsCaseSensitive: cs
            )
            return .success((proof, info))
        }
    }

    /// D5 step 3: `fstatat(AT_FDCWD, …, AT_SYMLINK_NOFOLLOW_ANY)` of the parent path (must be a
    /// directory) and of the exact leaf path. Absent with a canonical parent spelling → new leaf;
    /// a regular file whose opened `F_GETPATH` spelling equals the selected spelling → existing;
    /// anything else fails closed. Either way the selected spelling is proven canonical.
    static func proveLeaf(
        _ sel: ExportArtifactSelection, hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactLeafProof, ExportArtifactFailure> {
        let parentID: WorkspaceFileSystemIdentity
        switch hooks.noFollowStatus(sel.parentPath, step: .inspectParent) {
        case let .failure(fail):
            return .failure(fail.code == ELOOP ? .symbolicLinkInParentPath : .parentAuthorityUnavailable)
        case let .success(st) where DarwinFS.isDirectory(st): parentID = DarwinFS.identity(from: st)
        case let .success(st) where (st.st_mode & S_IFMT) == S_IFLNK: return .failure(.symbolicLinkInParentPath)
        case .success: return .failure(.parentAuthorityUnavailable)
        }
        return switch hooks.noFollowStatus(sel.leafPath, step: .inspectLeaf) {
        case let .failure(fail): proveMissingLeaf(sel, parentID: parentID, code: fail.code, hooks: hooks)
        case let .success(st): proveExistingLeaf(sel, parentID: parentID, leafStatus: st, hooks: hooks)
        }
    }

    private static func proveMissingLeaf(
        _ sel: ExportArtifactSelection, parentID: WorkspaceFileSystemIdentity, code: Int32,
        hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactLeafProof, ExportArtifactFailure> {
        guard code == ENOENT else {
            return .failure(code == ELOOP
                ? .symbolicLinkInParentPath
                : (code == ENOTDIR ? .namespaceChanged : .parentAuthorityUnavailable))
        }
        return switch hooks.pathAttributes(sel.parentPath, step: .canonicalizeParent, options: FSOPT_NOFOLLOW_ANY) {
        case let .failure(pf): .failure(pf.code == ELOOP ? .symbolicLinkInParentPath : .parentAuthorityUnavailable)
        case let .success(attrs) where !attrs.isDirectory || attrs.identity != parentID: .failure(.namespaceChanged)
        case let .success(attrs) where attrs.path.elementsEqual(sel.parentPath.utf8):
            .success(.init(state: .missing, parentIdentity: parentID, leafStatus: nil))
        case .success: .failure(.destinationAlias)
        }
    }

    private static func proveExistingLeaf(
        _ sel: ExportArtifactSelection, parentID: WorkspaceFileSystemIdentity, leafStatus: stat,
        hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactLeafProof, ExportArtifactFailure> {
        switch leafStatus.st_mode & S_IFMT {
        case S_IFREG: break
        case S_IFLNK: return .failure(.symbolicLinkDestination)
        default: return .failure(.nonRegularDestination)
        }
        let id = DarwinFS.identity(from: leafStatus)
        if let fail = proveCanonicalSpelling(sel, identity: id, hooks: hooks) { return .failure(fail) }
        return .success(.init(state: .regular(id), parentIdentity: parentID, leafStatus: leafStatus))
    }

    /// Opens the existing leaf with `O_NOFOLLOW_ANY` (which subsumes `O_NOFOLLOW`; the kernel
    /// rejects the two together with `EINVAL`) and requires the kernel's `F_GETPATH` spelling of that
    /// exact identity to equal the selected spelling byte for byte. On a case- or
    /// normalization-insensitive volume `fstatat` resolves an alias to the existing entry; the
    /// kernel path names a current vnode spelling, which can change after another hard-link
    /// lookup. A mismatch fails closed without enumerating the parent, even for a hard link.
    private static func proveCanonicalSpelling(
        _ sel: ExportArtifactSelection, identity: WorkspaceFileSystemIdentity, hooks: ExportArtifactWriterHooks
    ) -> ExportArtifactFailure? {
        let leafPath = sel.leafPath
        let fd: OwnedFD
        switch hooks.perform(.openLeaf, .open, path: leafPath, {
            DarwinFS.openat(AT_FDCWD, leafPath, flags: O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        }) {
        case let .failure(fail):
            return (fail.code == ELOOP || fail.code == ENOENT || fail.code == ENOTDIR)
                ? .namespaceChanged : .destinationUnreadable(code: fail.code)
        case let .success(raw): fd = OwnedFD(rawValue: raw)
        }
        let rawFD = fd.rawValue
        guard let opened = DarwinFS.fstat(rawFD), DarwinFS.isRegularFile(opened),
              DarwinFS.identity(from: opened) == identity
        else { return .namespaceChanged }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if case let .failure(fail) = hooks.perform(
            .openLeaf,
            .getPath,
            path: leafPath,
            { Darwin.fcntl(rawFD, F_GETPATH, &buf) }
        ) {
            return .destinationUnreadable(code: fail.code)
        }
        let returned = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        hooks.kernelPathObserver?(leafPath, returned)
        return (hooks.kernelPathOverrideForTesting?(leafPath, returned) ?? returned).elementsEqual(leafPath.utf8)
            ? nil : .destinationAlias
    }

    /// D5 step 1: the destination volume must advertise both exclusive and swap renaming, read
    /// from the existing leaf for an overwrite and from the parent URL for a new leaf.
    static func volumeCapabilityFailure(
        _ sel: ExportArtifactSelection, proof: ExportArtifactLeafProof, hooks: ExportArtifactWriterHooks
    ) -> ExportArtifactFailure? {
        guard let caps = hooks.capabilities(at: proof.state == .missing ? sel.parentURL : sel.leafURL),
              caps.exclusiveRename, caps.exchangeRename
        else { return .unsupportedVolumeSemantics }
        return nil
    }
}
