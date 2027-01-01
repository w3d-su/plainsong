import Darwin
import Foundation
import WorkspaceCore

/// The operation-private item-replacement directory, by its canonical symlink-free path.
struct ExportArtifactStagingDirectory {
    let path: String
    let identity: WorkspaceFileSystemIdentity
    var url: URL {
        WorkspaceLiteralFileURL.fileURL(path: path, isDirectory: true)
    }
}

/// The single staged file inside the item-replacement directory, written and synced.
struct ExportArtifactStagedFile {
    let path: String
    let identity: WorkspaceFileSystemIdentity
    let byteCount: Int64
    var url: URL {
        WorkspaceLiteralFileURL.fileURL(path: path, isDirectory: false)
    }
}

/// Staging could not be established. `removableDirectory` is an item-replacement directory the
/// writer must still remove (only while empty and identity-matched) or report by exact path.
/// `reportedURL` is a returned path whose absence could not be proven and that the writer may not
/// remove: it is always reported, never called a clean non-commit.
struct ExportArtifactStagingRefusal: Error {
    let failure: ExportArtifactFailure
    let removableDirectory: ExportArtifactStagingDirectory?
    let reportedURL: URL?

    init(
        _ failure: ExportArtifactFailure,
        removable: ExportArtifactStagingDirectory? = nil,
        reported: URL? = nil
    ) {
        self.failure = failure
        removableDirectory = removable
        reportedURL = reported
    }
}

enum ExportArtifactScaffoldingObs { case absent, identity(WorkspaceFileSystemIdentity), unobservable }

extension ExportArtifactWriter {
    /// D5 step 1, with the containment rule amended by the owner decision of 2026-09-30 (E2
    /// review). Obtains Foundation's item-replacement directory for the exact panel URL and
    /// accepts it only when it:
    /// - is not the chosen folder (compared by identity before anything else touches it);
    /// - has a canonical symlink-free spelling;
    /// - is either (a) outside the chosen folder, or (b) strictly inside the injected
    ///   app-private root while the chosen folder is a proper ancestor of that root, and is never
    ///   the chosen folder's direct child;
    /// - sits on the destination's device (the existing leaf for an overwrite, the parent path
    ///   for a new leaf).
    ///
    /// Otherwise it fails closed with no copy fallback. A volume root that Foundation would stage
    /// inside is refused before Foundation is asked (owner decision 2026-11-29).
    static func establishStagingDirectory(
        _ sel: ExportArtifactSelection, proof: ExportArtifactLeafProof, volumeIsCaseSensitive: Bool,
        appPrivateRoot: URL?, hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactStagingDirectory, ExportArtifactStagingRefusal> {
        // The app-private root is proven before Foundation is asked for a directory, so its
        // `create: true` cannot have created the root or any of its parents.
        let privateRoot = provenPrivateRoot(appPrivateRoot, hooks: hooks)
        if hooks.isVolumeRoot(sel.parentURL) == true, !privateRootMatchesDevice(
            privateRoot,
            proof.parentIdentity.device,
            hooks
        ) {
            return .failure(.init(.volumeRootDestination))
        }
        return openReturnedStaging(sel, parentIdentity: proof.parentIdentity, hooks: hooks).flatMap { returned in
            validateStaging(
                returned,
                sel: sel,
                proof: proof,
                caseSensitive: volumeIsCaseSensitive,
                privateRoot: privateRoot,
                hooks: hooks
            )
        }
    }

    private static func privateRootMatchesDevice(
        _ privateRoot: String?, _ device: UInt64, _ hooks: ExportArtifactWriterHooks
    ) -> Bool {
        guard let root = privateRoot, case let .success(st) = hooks.noFollowStatus(root, step: .inspectPrivateRoot),
              DarwinFS.isDirectory(st)
        else { return false }
        return DarwinFS.identity(from: st).device == device
    }

    private static func openReturnedStaging(
        _ sel: ExportArtifactSelection, parentIdentity: WorkspaceFileSystemIdentity, hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactStagingDirectory, ExportArtifactStagingRefusal> {
        guard let returnedURL = try? hooks.stagingDirectory(for: sel.destinationURL),
              let literal = try? WorkspaceLiteralFileURL.absolutePath(of: returnedURL)
        else { return .failure(.init(.stagingDirectoryUnavailable)) }
        let retPath = WorkspaceRootContainment.normalizedDirectoryPath(literal)
        let retURL = WorkspaceLiteralFileURL.fileURL(path: retPath, isDirectory: true)
        return switch hooks.noFollowStatus(retPath, step: .inspectStagingDirectory, flags: AT_SYMLINK_NOFOLLOW) {
        case let .failure(fail) where fail.code == ENOENT: .failure(.init(.stagingDirectoryUnavailable))
        case .failure: .failure(.init(.stagingDirectoryUnavailable, reported: retURL))
        case let .success(st) where !DarwinFS.isDirectory(st): .failure(.init(
                .stagingDirectoryUnavailable,
                reported: retURL
            ))
        case let .success(st)
            where DarwinFS
            .identity(from: st) == parentIdentity: .failure(.init(.stagingDirectoryInsideDestinationFolder))
        case let .success(st): .success(.init(path: retPath, identity: DarwinFS.identity(from: st)))
        }
    }

    // swiftlint:disable:next function_parameter_count
    private static func validateStaging(
        _ returned: ExportArtifactStagingDirectory, sel: ExportArtifactSelection, proof: ExportArtifactLeafProof,
        caseSensitive: Bool, privateRoot: String?, hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactStagingDirectory, ExportArtifactStagingRefusal> {
        guard case let .success(attrs) = hooks.pathAttributes(
                  returned.path,
                  step: .canonicalizeStagingDirectory,
                  options: FSOPT_NOFOLLOW
              ),
              attrs.isDirectory, attrs.identity == returned.identity,
              let spelling = String(bytes: attrs.path, encoding: .utf8),
              case let canonicalPath = WorkspaceRootContainment.normalizedDirectoryPath(spelling),
              case let .success(cst) = hooks.noFollowStatus(canonicalPath, step: .inspectStagingDirectory),
              DarwinFS.isDirectory(cst), DarwinFS.identity(from: cst) == returned.identity
        else { return .failure(.init(.stagingDirectoryUnavailable, removable: returned)) }
        let dir = ExportArtifactStagingDirectory(path: canonicalPath, identity: returned.identity)
        if let fail = stagingContainmentFailure(
            dir,
            sel: sel,
            parentID: proof.parentIdentity,
            caseSensitive: caseSensitive,
            privateRoot: privateRoot,
            hooks: hooks
        ) {
            return .failure(.init(fail, removable: dir))
        }
        let destDevice = proof.leafStatus.map { DarwinFS.deviceID($0.st_dev) } ?? proof.parentIdentity.device
        guard dir.identity.device == destDevice else {
            return .failure(.init(.stagingDirectoryOnDifferentDevice, removable: dir))
        }
        return .success(dir)
    }

    // swiftlint:disable:next function_parameter_count
    private static func stagingContainmentFailure(
        _ dir: ExportArtifactStagingDirectory, sel: ExportArtifactSelection, parentID: WorkspaceFileSystemIdentity,
        caseSensitive: Bool, privateRoot: String?, hooks: ExportArtifactWriterHooks
    ) -> ExportArtifactFailure? {
        switch hooks.noFollowStatus("\(dir.path)/..", step: .inspectStagingDirectory) {
        case let .success(st)
            where DarwinFS.identity(from: st) == parentID: return .stagingDirectoryInsideDestinationFolder
        case .success: break
        case .failure: return .stagingDirectoryUnavailable
        }
        guard pathLies(dir.path, inside: sel.parentPath, caseSensitive: caseSensitive) else { return nil }
        guard let root = privateRoot, pathLiesStrictly(dir.path, inside: root), pathLiesStrictly(
            root,
            inside: sel.parentPath
        )
        else { return .stagingDirectoryInsideDestinationFolder }
        return nil
    }

    /// The app-private root's canonical spelling, proven before any staging directory exists.
    /// The root must already be a directory reached with no symlink anywhere, the final
    /// component included (`AT_SYMLINK_NOFOLLOW_ANY`; `FSOPT_NOFOLLOW_ANY` alone reports a
    /// final-component symlink as itself), and one `getattrlist` observation must report that
    /// same directory identity with its kernel spelling. If the root is missing, is not a
    /// directory, or cannot be proven, there is no root and only rule (a) applies.
    private static func provenPrivateRoot(_ root: URL?, hooks: ExportArtifactWriterHooks) -> String? {
        guard let root, let lit = try? WorkspaceLiteralFileURL.absolutePath(of: root) else { return nil }
        let rootPath = WorkspaceRootContainment.normalizedDirectoryPath(lit)
        guard case let .success(st) = hooks.noFollowStatus(rootPath, step: .inspectPrivateRoot),
              DarwinFS.isDirectory(st),
              case let .success(attrs) = hooks.pathAttributes(
                  rootPath,
                  step: .canonicalizePrivateRoot,
                  options: FSOPT_NOFOLLOW_ANY
              ),
              attrs.isDirectory, attrs.identity == DarwinFS.identity(from: st),
              let spelling = String(bytes: attrs.path, encoding: .utf8)
        else { return nil }
        return WorkspaceRootContainment.normalizedDirectoryPath(spelling)
    }

    /// Component-bounded containment on NFC (and, on a case-insensitive volume, case-folded)
    /// spellings: the identity checks catch Foundation's sibling fallback; this catches deeper
    /// nesting under the chosen folder. A path equal to `directory` also counts as inside.
    static func pathLies(_ path: String, inside dir: String, caseSensitive: Bool) -> Bool {
        func key(_ comp: Substring) -> String {
            let norm = String(comp).precomposedStringWithCanonicalMapping
            return caseSensitive ? norm : norm.folding(options: [.caseInsensitive], locale: nil)
                .precomposedStringWithCanonicalMapping
        }
        let pc = path.splitOnPathSeparator(omittingEmptySubsequences: true).map(key)
        let dc = dir.splitOnPathSeparator(omittingEmptySubsequences: true).map(key)
        return pc.count >= dc.count && zip(pc, dc).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }

    /// Strict, byte-exact, component-wise containment of two canonical spellings. It is used
    /// only to accept staging, so it never folds case or normalization.
    static func pathLiesStrictly(_ path: String, inside ancestor: String) -> Bool {
        let pc = path.splitOnPathSeparator(omittingEmptySubsequences: true)
        let ac = ancestor.splitOnPathSeparator(omittingEmptySubsequences: true)
        return pc.count > ac.count && zip(pc, ac).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }

    static func observeFoundationScaffolding(
        _ sel: ExportArtifactSelection, appPrivateRoot: URL?, hooks: ExportArtifactWriterHooks
    ) -> [(path: String, before: ExportArtifactScaffoldingObs)] {
        var paths = ["\(sel.parentPath)/.TemporaryItems", "\(sel.parentPath)/.TemporaryItems/folders.\(getuid())"]
        if let appPrivateRoot, let rootPath = try? WorkspaceLiteralFileURL.absolutePath(of: appPrivateRoot),
           pathLiesStrictly(rootPath, inside: sel.parentPath)
        {
            let comps = rootPath.splitOnPathSeparator()
            for count in (sel.parentPath.splitOnPathSeparator().count + 1) ... comps.count {
                paths.append("/" + comps.prefix(count).joined(separator: "/"))
            }
        }
        return paths.map { path in
            let obs: ExportArtifactScaffoldingObs = switch hooks.noFollowStatus(
                path,
                step: .inspectFoundationScaffolding
            ) {
            case let .success(st): .identity(DarwinFS.identity(from: st))
            case let .failure(fail) where fail.code == ENOENT: .absent
            case .failure: .unobservable
            }
            return (path, obs)
        }
    }

    /// An ancestor is clean only if absent now, or still names its pre-operation identity. A
    /// failed post-observation after a known identity or known absence is always uncertain.
    /// If both observations are inaccessible, it is relevant only when Foundation returned a
    /// path below that ancestor; otherwise it does not prove an unrelated inaccessible path changed.
    static func unprovenFoundationScaffolding(
        _ observations: [(path: String, before: ExportArtifactScaffoldingObs)],
        result: Result<ExportArtifactStagingDirectory, ExportArtifactStagingRefusal>, hooks: ExportArtifactWriterHooks
    ) -> [URL] {
        let returnedPath: String? = switch result {
        case let .success(dir): dir.path
        case let .failure(ref): ref.removableDirectory?.path ?? ref.reportedURL?.path(percentEncoded: false)
        }
        return observations.compactMap { path, before in
            switch hooks.noFollowStatus(path, step: .inspectFoundationScaffolding) {
            case let .success(st):
                if case let .identity(prev) = before, DarwinFS.identity(from: st) == prev { return nil }
            case let .failure(fail):
                guard fail.code != ENOENT else { return nil }
                if case .unobservable = before,
                   returnedPath.map({ pathLies($0, inside: path, caseSensitive: true) }) != true { return nil }
            }
            return WorkspaceLiteralFileURL.fileURL(path: path, isDirectory: true)
        }
    }
}
