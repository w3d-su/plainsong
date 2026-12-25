import Darwin
import Foundation
import WorkspaceCore

struct ExportArtifactSelection {
    let destinationURL: URL
    let parentPath: String
    let leaf: String
    var leafPath: String {
        parentPath == "/" ? "/\(leaf)" : "\(parentPath)/\(leaf)"
    }

    var leafURL: URL {
        WorkspaceLiteralFileURL.fileURL(path: leafPath, isDirectory: false)
    }

    var parentURL: URL {
        WorkspaceLiteralFileURL.fileURL(path: parentPath, isDirectory: true)
    }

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

struct ExportArtifactLeafProof {
    let state: WorkspaceNoFollowFileTargetState
    let parentIdentity: WorkspaceFileSystemIdentity
    let leafStatus: stat?
}

struct ExportArtifactPreflight {
    let proof: ExportArtifactLeafProof
    let inspection: ExportArtifactLeafInspection
}

struct ExportArtifactStagingDirectory {
    let path: String
    let identity: WorkspaceFileSystemIdentity
    var url: URL {
        WorkspaceLiteralFileURL.fileURL(path: path, isDirectory: true)
    }
}

struct ExportArtifactStagedFile {
    let path: String
    let identity: WorkspaceFileSystemIdentity
    let byteCount: Int64
    var url: URL {
        WorkspaceLiteralFileURL.fileURL(path: path, isDirectory: false)
    }
}

struct ExportArtifactStagingRefusal: Error {
    let failure: ExportArtifactFailure
    let removableDirectory: ExportArtifactStagingDirectory?
    let reportedURL: URL?
}

enum ExportArtifactStagedEntry { case none, file(ExportArtifactStagedFile), unproven(path: String) }
struct ExportArtifactStagingFailure: Error { let failure: ExportArtifactFailure; let entry: ExportArtifactStagedEntry }

struct ExportArtifactResidueClassifier {
    let approvedIdentity: WorkspaceFileSystemIdentity?
    let writerIdentity: WorkspaceFileSystemIdentity?
    func contents(of id: WorkspaceFileSystemIdentity) -> ExportArtifactResidueContents {
        id == approvedIdentity ? .displacedOriginal : (id == writerIdentity ? .writerBytes : .unknown)
    }

    func residue(_ url: URL, status: stat) -> ExportArtifactResidue {
        guard (status.st_mode & S_IFMT) == S_IFREG else { return .retained(url, holding: .unknown) }
        return .retained(url, holding: contents(of: DarwinFS.identity(from: status)))
    }
}

struct ExportArtifactScaffolding {
    enum Obs { case absent, identity(WorkspaceFileSystemIdentity), unobservable }
    let path: String
    let before: Obs
}

extension ExportArtifactWriter {
    static func inspect(
        _ sel: ExportArtifactSelection,
        hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactPreflight, ExportArtifactFailure> {
        proveLeaf(sel, hooks: hooks).flatMap { proof in
            guard let vals = try? sel.parentURL.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]),
                  let caseSensitive = vals.volumeSupportsCaseSensitiveNames
            else { return .failure(.parentAuthorityUnavailable) }
            return .success(.init(proof: proof, inspection: .init(
                state: proof.state,
                canonicalLeafURL: sel.leafURL,
                parentIdentity: proof.parentIdentity,
                volumeIsCaseSensitive: caseSensitive
            )))
        }
    }

    static func proveLeaf(
        _ sel: ExportArtifactSelection,
        hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactLeafProof, ExportArtifactFailure> {
        let parentID: WorkspaceFileSystemIdentity
        switch hooks.noFollowStatus(sel.parentPath, step: .inspectParent) {
        case let .failure(fail): return .failure(fail
                .code == ELOOP ? .symbolicLinkInParentPath : .parentAuthorityUnavailable)
        case let .success(st) where (st.st_mode & S_IFMT) == S_IFDIR: parentID = DarwinFS.identity(from: st)
        case let .success(st) where (st.st_mode & S_IFMT) == S_IFLNK: return .failure(.symbolicLinkInParentPath)
        case .success: return .failure(.parentAuthorityUnavailable)
        }
        switch hooks.noFollowStatus(sel.leafPath, step: .inspectLeaf) {
        case let .failure(fail):
            return proveMissingLeaf(sel, parentID: parentID, failureCode: fail.code, hooks: hooks)
        case let .success(leafStatus):
            return proveExistingLeaf(sel, parentID: parentID, leafStatus: leafStatus, hooks: hooks)
        }
    }

    private static func proveMissingLeaf(
        _ sel: ExportArtifactSelection,
        parentID: WorkspaceFileSystemIdentity,
        failureCode: Int32,
        hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactLeafProof, ExportArtifactFailure> {
        switch failureCode {
        case ENOENT:
            switch hooks.pathAttributes(sel.parentPath, step: .canonicalizeParent, options: FSOPT_NOFOLLOW_ANY) {
            case let .failure(pf):
                .failure(pf.code == ELOOP ? .symbolicLinkInParentPath : .parentAuthorityUnavailable)
            case let .success(attrs) where !attrs.isDirectory || attrs.identity != parentID:
                .failure(.namespaceChanged)
            case let .success(attrs) where attrs.path.elementsEqual(sel.parentPath.utf8):
                .success(.init(state: .missing, parentIdentity: parentID, leafStatus: nil))
            case .success:
                .failure(.destinationAlias)
            }
        case ELOOP: .failure(.symbolicLinkInParentPath)
        case ENOTDIR: .failure(.namespaceChanged)
        default: .failure(.parentAuthorityUnavailable)
        }
    }

    private static func proveExistingLeaf(
        _ sel: ExportArtifactSelection,
        parentID: WorkspaceFileSystemIdentity,
        leafStatus: stat,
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

    private static func proveCanonicalSpelling(
        _ sel: ExportArtifactSelection,
        identity: WorkspaceFileSystemIdentity,
        hooks: ExportArtifactWriterHooks
    ) -> ExportArtifactFailure? {
        let leafPath = sel.leafPath
        let fd: OwnedFD
        switch hooks.perform(.openLeaf, .open, path: leafPath, {
            leafPath.withCStringPreservingErrno { Darwin.open($0, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC) }
        }) {
        case let .failure(fail):
            return (fail.code == ELOOP || fail.code == ENOENT || fail.code == ENOTDIR)
                ? .namespaceChanged
                : .destinationUnreadable(code: fail.code)
        case let .success(raw): fd = OwnedFD(rawValue: raw)
        }
        let rawFD = fd.rawValue
        var opened = stat()
        guard Darwin.fstat(rawFD, &opened) == 0, DarwinFS.isRegularFile(opened),
              DarwinFS.identity(from: opened) == identity
        else { return .namespaceChanged }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if case let .failure(fail) = hooks.perform(.openLeaf, .getPath, path: leafPath, {
            Darwin.fcntl(rawFD, F_GETPATH, &buf)
        }) { return .destinationUnreadable(code: fail.code) }
        let returned = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        hooks.kernelPathObserver?(leafPath, returned)
        let kernel = hooks.kernelPathOverrideForTesting?(leafPath, returned) ?? returned
        return kernel.elementsEqual(leafPath.utf8) ? nil : .destinationAlias
    }

    static func volumeCapabilityFailure(
        _ sel: ExportArtifactSelection,
        proof: ExportArtifactLeafProof,
        hooks: ExportArtifactWriterHooks
    ) -> ExportArtifactFailure? {
        let url = proof.state == .missing ? sel.parentURL : sel.leafURL
        guard let caps = hooks.capabilities(at: url), caps.exclusiveRename else { return .unsupportedVolumeSemantics }
        if case .regular = proof.state, !caps.exchangeRename { return .unsupportedVolumeSemantics }
        return nil
    }

    static func establishStagingDirectory(
        _ sel: ExportArtifactSelection,
        preflight: ExportArtifactPreflight,
        appPrivateRoot: URL?,
        hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactStagingDirectory, ExportArtifactStagingRefusal> {
        let privateRoot = provenPrivateRoot(appPrivateRoot, hooks: hooks)
        if let refusal = checkVolumeRoot(sel, preflight: preflight, privateRoot: privateRoot, hooks: hooks) {
            return .failure(refusal)
        }
        return openReturnedStagingDirectory(sel, preflight: preflight, hooks: hooks).flatMap { returned in
            validateStagingDirectory(returned, sel: sel, preflight: preflight, privateRoot: privateRoot, hooks: hooks)
        }
    }

    private static func checkVolumeRoot(
        _ sel: ExportArtifactSelection,
        preflight: ExportArtifactPreflight,
        privateRoot: String?,
        hooks: ExportArtifactWriterHooks
    ) -> ExportArtifactStagingRefusal? {
        guard hooks.isVolumeRoot(sel.parentURL) == true else { return nil }
        let sameDev = privateRoot.flatMap { root -> Bool? in
            guard case let .success(st) = hooks.noFollowStatus(root, step: .inspectPrivateRoot),
                  (st.st_mode & S_IFMT) == S_IFDIR
            else { return false }
            return DarwinFS.identity(from: st).device == preflight.proof.parentIdentity.device
        } ?? false
        return sameDev ? nil : .init(failure: .volumeRootDestination, removableDirectory: nil, reportedURL: nil)
    }

    private static func openReturnedStagingDirectory(
        _ sel: ExportArtifactSelection,
        preflight: ExportArtifactPreflight,
        hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactStagingDirectory, ExportArtifactStagingRefusal> {
        guard let returnedURL = try? hooks.stagingDirectory(for: sel.destinationURL),
              let literal = try? WorkspaceLiteralFileURL.absolutePath(of: returnedURL)
        else { return .failure(.init(failure: .stagingDirectoryUnavailable, removableDirectory: nil, reportedURL: nil))
        }
        let retPath = WorkspaceRootContainment.normalizedDirectoryPath(literal)
        let retFileURL = WorkspaceLiteralFileURL.fileURL(path: retPath, isDirectory: true)
        switch hooks.noFollowStatus(retPath, step: .inspectStagingDirectory, flags: AT_SYMLINK_NOFOLLOW) {
        case let .failure(fail) where fail.code == ENOENT:
            return .failure(.init(failure: .stagingDirectoryUnavailable, removableDirectory: nil, reportedURL: nil))
        case .failure:
            return .failure(.init(
                failure: .stagingDirectoryUnavailable,
                removableDirectory: nil,
                reportedURL: retFileURL
            ))
        case let .success(st) where (st.st_mode & S_IFMT) != S_IFDIR:
            return .failure(.init(
                failure: .stagingDirectoryUnavailable,
                removableDirectory: nil,
                reportedURL: retFileURL
            ))
        case let .success(st) where DarwinFS.identity(from: st) == preflight.proof.parentIdentity:
            return .failure(.init(
                failure: .stagingDirectoryInsideDestinationFolder,
                removableDirectory: nil,
                reportedURL: nil
            ))
        case let .success(st):
            return .success(.init(path: retPath, identity: DarwinFS.identity(from: st)))
        }
    }

    private static func validateStagingDirectory(
        _ returned: ExportArtifactStagingDirectory,
        sel: ExportArtifactSelection,
        preflight: ExportArtifactPreflight,
        privateRoot: String?,
        hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactStagingDirectory, ExportArtifactStagingRefusal> {
        guard case let .success(attrs) = hooks.pathAttributes(
                  returned.path, step: .canonicalizeStagingDirectory, options: FSOPT_NOFOLLOW
              ),
              attrs.isDirectory, attrs.identity == returned.identity,
              let spelling = String(bytes: attrs.path, encoding: .utf8),
              case let canonicalPath = WorkspaceRootContainment.normalizedDirectoryPath(spelling),
              case let .success(cst) = hooks.noFollowStatus(canonicalPath, step: .inspectStagingDirectory),
              (cst.st_mode & S_IFMT) == S_IFDIR, DarwinFS.identity(from: cst) == returned.identity
        else { return .failure(.init(
            failure: .stagingDirectoryUnavailable,
            removableDirectory: returned,
            reportedURL: nil
        )) }
        let directory = ExportArtifactStagingDirectory(path: canonicalPath, identity: returned.identity)
        if let fail = containmentFailure(
            directory,
            sel: sel,
            preflight: preflight,
            privateRoot: privateRoot,
            hooks: hooks
        ) {
            return .failure(.init(failure: fail, removableDirectory: directory, reportedURL: nil))
        }
        let destDevice = preflight.proof.leafStatus.map { DarwinFS.deviceID($0.st_dev) } ?? preflight.proof
            .parentIdentity.device
        guard directory.identity.device == destDevice else {
            return .failure(.init(
                failure: .stagingDirectoryOnDifferentDevice,
                removableDirectory: directory,
                reportedURL: nil
            ))
        }
        return .success(directory)
    }

    private static func containmentFailure(
        _ dir: ExportArtifactStagingDirectory,
        sel: ExportArtifactSelection,
        preflight: ExportArtifactPreflight,
        privateRoot: String?,
        hooks: ExportArtifactWriterHooks
    ) -> ExportArtifactFailure? {
        switch hooks.noFollowStatus("\(dir.path)/..", step: .inspectStagingDirectory) {
        case let .success(st) where DarwinFS.identity(from: st) == preflight.proof.parentIdentity:
            return .stagingDirectoryInsideDestinationFolder
        case .success: break
        case .failure: return .stagingDirectoryUnavailable
        }
        guard pathLies(dir.path, inside: sel.parentPath, caseSensitive: preflight.inspection.volumeIsCaseSensitive)
        else {
            return nil
        }
        guard let root = privateRoot, pathLiesStrictly(dir.path, inside: root),
              pathLiesStrictly(root, inside: sel.parentPath)
        else { return .stagingDirectoryInsideDestinationFolder }
        return nil
    }

    private static func provenPrivateRoot(_ root: URL?, hooks: ExportArtifactWriterHooks) -> String? {
        guard let root, let lit = try? WorkspaceLiteralFileURL.absolutePath(of: root) else { return nil }
        let rootPath = WorkspaceRootContainment.normalizedDirectoryPath(lit)
        guard case let .success(st) = hooks.noFollowStatus(rootPath, step: .inspectPrivateRoot),
              (st.st_mode & S_IFMT) == S_IFDIR,
              case let .success(attrs) = hooks.pathAttributes(
                  rootPath, step: .canonicalizePrivateRoot, options: FSOPT_NOFOLLOW_ANY
              ),
              attrs.isDirectory, attrs.identity == DarwinFS.identity(from: st),
              let spelling = String(bytes: attrs.path, encoding: .utf8)
        else { return nil }
        return WorkspaceRootContainment.normalizedDirectoryPath(spelling)
    }

    static func pathLies(_ path: String, inside dir: String, caseSensitive: Bool) -> Bool {
        func key(_ comp: Substring) -> String {
            let norm = String(comp).precomposedStringWithCanonicalMapping
            return caseSensitive
                ? norm
                : norm.folding(options: [.caseInsensitive], locale: nil).precomposedStringWithCanonicalMapping
        }
        let pc = path.splitOnPathSeparator(omittingEmptySubsequences: true).map(key)
        let dc = dir.splitOnPathSeparator(omittingEmptySubsequences: true).map(key)
        return pc.count >= dc.count && zip(pc, dc).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }

    static func pathLiesStrictly(_ path: String, inside ancestor: String) -> Bool {
        let pc = path.splitOnPathSeparator(omittingEmptySubsequences: true)
        let ac = ancestor.splitOnPathSeparator(omittingEmptySubsequences: true)
        return pc.count > ac.count && zip(pc, ac).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }

    static func removeStagingDirectory(_ dir: ExportArtifactStagingDirectory,
                                       hooks: ExportArtifactWriterHooks) -> Bool
    {
        switch hooks.noFollowStatus(dir.path, step: .proveRemoved) {
        case let .failure(fail): return fail.code == ENOENT
        case let .success(st):
            guard (st.st_mode & S_IFMT) == S_IFDIR, DarwinFS.identity(from: st) == dir.identity else { return false }
        }
        guard case .success = hooks.perform(.removeStagingDirectory, .rmdir, path: dir.path, {
            dir.path
                .withCStringPreservingErrno { Darwin.unlinkat(AT_FDCWD, $0, AT_REMOVEDIR | AT_SYMLINK_NOFOLLOW_ANY) }
        }) else { return false }
        if case let .failure(fail) = hooks.noFollowStatus(dir.path, step: .proveRemoved) { return fail.code == ENOENT }
        return false
    }

    static func observeFoundationScaffolding(
        _ sel: ExportArtifactSelection, appPrivateRoot: URL?, hooks: ExportArtifactWriterHooks
    ) -> [ExportArtifactScaffolding] {
        var paths = ["\(sel.parentPath)/.TemporaryItems", "\(sel.parentPath)/.TemporaryItems/folders.\(getuid())"]
        if let appPrivateRoot, let rootPath = try? WorkspaceLiteralFileURL.absolutePath(of: appPrivateRoot),
           pathLiesStrictly(rootPath, inside: sel.parentPath)
        {
            let comps = rootPath.splitOnPathSeparator()
            let pCount = sel.parentPath.splitOnPathSeparator().count
            for count in (pCount + 1) ... comps.count {
                paths.append("/" + comps.prefix(count).joined(separator: "/"))
            }
        }
        return paths.map { path in
            let obs: ExportArtifactScaffolding.Obs = switch hooks.noFollowStatus(
                path,
                step: .inspectFoundationScaffolding
            ) {
            case let .success(st): .identity(DarwinFS.identity(from: st))
            case let .failure(fail) where fail.code == ENOENT: .absent
            case .failure: .unobservable
            }
            return ExportArtifactScaffolding(path: path, before: obs)
        }
    }

    static func unprovenFoundationScaffolding(
        _ observations: [ExportArtifactScaffolding],
        result: Result<ExportArtifactStagingDirectory, ExportArtifactStagingRefusal>,
        hooks: ExportArtifactWriterHooks
    ) -> [URL] {
        let returnedPath: String? = switch result {
        case let .success(dir): dir.path
        case let .failure(ref): ref.removableDirectory?.path ?? ref.reportedURL?.path(percentEncoded: false)
        }
        return observations.compactMap { obs in
            switch hooks.noFollowStatus(obs.path, step: .inspectFoundationScaffolding) {
            case let .success(st):
                if case let .identity(before) = obs.before, DarwinFS.identity(from: st) == before { return nil }
            case let .failure(fail):
                guard fail.code != ENOENT else { return nil }
                if case .unobservable = obs.before,
                   returnedPath.map({ pathLies($0, inside: obs.path, caseSensitive: true) }) != true { return nil }
            }
            return WorkspaceLiteralFileURL.fileURL(path: obs.path, isDirectory: true)
        }
    }
}
