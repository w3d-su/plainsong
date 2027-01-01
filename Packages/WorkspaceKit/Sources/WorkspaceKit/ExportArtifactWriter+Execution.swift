import Darwin
import Foundation

/// The consumed request's values plus the caller's app-private staging root.
struct ExportArtifactWritePlan {
    let bytes: Data
    let disposition: ExportArtifactDisposition
    let appPrivateRoot: URL?
}

/// One operation's fixed facts after staging, used to publish, clean up, and report.
struct ExportArtifactOperation {
    let selection: ExportArtifactSelection
    let directory: ExportArtifactStagingDirectory
    let approved: WorkspaceNoFollowFileTargetState
    let parentIdentity: WorkspaceFileSystemIdentity
    let hooks: ExportArtifactWriterHooks

    var approvedIdentity: WorkspaceFileSystemIdentity? {
        if case let .regular(id) = approved { return id }
        return nil
    }

    var isExclusive: Bool {
        approved == .missing
    }

    func contents(of id: WorkspaceFileSystemIdentity,
                  writer: WorkspaceFileSystemIdentity?) -> ExportArtifactResidueContents
    {
        id == approvedIdentity ? .displacedOriginal : (id == writer ? .writerBytes : .unknown)
    }

    func classifyResidue(_ url: URL, status: stat, writer: WorkspaceFileSystemIdentity?) -> ExportArtifactResidue {
        guard DarwinFS.isRegularFile(status) else { return .retained(url, holding: .unknown) }
        return .retained(url, holding: contents(of: DarwinFS.identity(from: status), writer: writer))
    }

    func coordinatedIfUbiquitous(_ run: () -> ExportArtifactPublication) -> ExportArtifactPublication {
        guard hooks.ubiquitous(selection.leafURL) || hooks.ubiquitous(selection.parentURL) else { return run() }
        guard case .success = hooks.perform(.coordinate, .coordinate, path: selection.leafPath, { 0 }) else {
            return .notPublished(.coordinationFailed)
        }
        func stripPrivate(_ path: String) -> String {
            for prefix in ["/private/var/", "/private/tmp/", "/private/etc/"]
                where path.utf8.starts(with: prefix.utf8)
            {
                return String(bytes: path.utf8.dropFirst(8), encoding: .utf8) ?? path
            }
            return path
        }
        var pub: ExportArtifactPublication?
        var coordErr: NSError?
        let requested = stripPrivate(selection.destinationURL.path(percentEncoded: false))
        hooks.makeFileCoordinator().coordinate(
            writingItemAt: selection.destinationURL,
            options: .forReplacing,
            error: &coordErr
        ) { url in
            guard url.isFileURL, stripPrivate(url.path(percentEncoded: false)).utf8.elementsEqual(requested.utf8) else {
                pub = .notPublished(.namespaceChanged)
                return
            }
            pub = run()
        }
        return pub ?? .notPublished(.coordinationFailed)
    }

    func publish(_ staged: ExportArtifactStagedFile) -> ExportArtifactPublication {
        hooks.beforeStep?(.reproveLeaf)
        if hooks.injectedFailure?(.reproveLeaf) != nil { return .notPublished(.namespaceChanged) }
        switch ExportArtifactWriter.proveLeaf(selection, hooks: hooks) {
        case let .failure(fail): return .notPublished(fail)
        case let .success(proof):
            guard proof.parentIdentity == parentIdentity else { return .notPublished(.namespaceChanged) }
            guard proof.state == approved else { return .notPublished(.destinationIdentityChanged) }
        }
        let flags = UInt32(isExclusive ? RENAME_EXCL : RENAME_SWAP)
        switch hooks.perform(.publish, .rename, path: selection.leafPath, {
            DarwinFS.renameNoFollow(from: AT_FDCWD, staged.path, to: AT_FDCWD, selection.leafPath, flags: flags)
        }) {
        case let .failure(fail): return .notPublished(publishFailure(fail.code))
        case .success: return postflight(staged)
        }
    }

    func finish(_ publication: ExportArtifactPublication,
                _ staged: ExportArtifactStagedFile) -> ExportArtifactWriteOutcome
    {
        switch publication {
        case let .notPublished(fail): return abandon(fail, .file(staged))
        case let .verified(st):
            let res = approvedIdentity.map { removeEntry(
                staged.path,
                expected: $0,
                writer: staged.identity,
                step: .unlinkDisplaced
            ) } ?? .none
            return cleanupOutcome(res, staged.url, .holdsWriterBytes) {
                .committed(.init(selectedURL: selection.destinationURL, metadata: DarwinFS.metadata(from: st)))
            }
        case .reversed:
            let res = removeEntry(staged.path, expected: staged.identity, writer: staged.identity, step: .unlinkStaged)
            return cleanupOutcome(res, staged.url, .provenUnchanged) { .notCommitted(.namespaceChanged) }
        case .unverified:
            return cleanupOutcome(
                observeResidue(staged.path, writer: staged.identity),
                staged.url,
                .unknown,
                forceReason: .namespaceChanged
            )
        }
    }

    func abandon(_ failure: ExportArtifactFailure, _ entry: ExportArtifactStagedEntry) -> ExportArtifactWriteOutcome {
        switch entry {
        case .none:
            return cleanupOutcome(.none, nil, .provenUnchanged) { .notCommitted(failure) }
        case let .file(staged):
            let res = removeEntry(staged.path, expected: staged.identity, writer: staged.identity, step: .unlinkStaged)
            return cleanupOutcome(res, staged.url, .provenUnchanged) { .notCommitted(failure) }
        case let .unproven(path):
            let url = WorkspaceLiteralFileURL.fileURL(path: path, isDirectory: false)
            return cleanupOutcome(.removalIndeterminate(url), url, .provenUnchanged, forceReason: .cleanupFailed)
        }
    }

    private func publishFailure(_ code: Int32) -> ExportArtifactFailure {
        switch code {
        case EEXIST: .destinationAlreadyExists
        case ENOENT: isExclusive ? .namespaceChanged : .destinationMissing
        case ELOOP: .symbolicLinkInParentPath
        case ENOTSUP: .unsupportedVolumeSemantics
        case EXDEV: .stagingDirectoryOnDifferentDevice
        case EPERM, EACCES: .publicationNotPermitted(code: code)
        default: .writeFailed(.unreadable)
        }
    }

    private func postflight(_ staged: ExportArtifactStagedFile) -> ExportArtifactPublication {
        let leafPath = selection.leafPath
        let leaf = hooks.noFollowStatus(leafPath, step: .postflight)
        let displaced = hooks.noFollowStatus(staged.path, step: .postflight)
        let stagedOK: Bool = if isExclusive {
            if case let .failure(fail) = displaced { fail.code == ENOENT } else { false }
        } else { holds(displaced, approvedIdentity) }
        if case let .success(st) = leaf, holds(leaf, staged.identity), Int64(st.st_size) == staged.byteCount, stagedOK {
            return .verified(st)
        }
        guard !isExclusive,
              holds(hooks.noFollowStatus(leafPath, step: .twoNameProof), staged.identity),
              holds(hooks.noFollowStatus(staged.path, step: .twoNameProof), approvedIdentity),
              case .success = hooks.perform(.reverseSwap, .rename, path: leafPath, {
                  DarwinFS.renameNoFollow(
                      from: AT_FDCWD,
                      staged.path,
                      to: AT_FDCWD,
                      leafPath,
                      flags: UInt32(RENAME_SWAP)
                  )
              }),
              holds(hooks.noFollowStatus(leafPath, step: .reversalProof), approvedIdentity),
              holds(hooks.noFollowStatus(staged.path, step: .reversalProof), staged.identity)
        else { return .unverified }
        return .reversed
    }

    private func holds(_ obs: Result<stat, ExportArtifactSyscallFailure>, _ id: WorkspaceFileSystemIdentity?) -> Bool {
        guard let id, case let .success(st) = obs else { return false }
        return DarwinFS.isRegularFile(st) && DarwinFS.identity(from: st) == id
    }

    private func removeEntry(
        _ path: String, expected: WorkspaceFileSystemIdentity, writer: WorkspaceFileSystemIdentity?,
        step: ExportArtifactWriterStep
    ) -> ExportArtifactResidue {
        let url = WorkspaceLiteralFileURL.fileURL(path: path, isDirectory: false)
        switch hooks.noFollowStatus(path, step: .proveRemoved) {
        case let .failure(fail) where fail.code == ENOENT: return .none
        case .failure: return .removalIndeterminate(url)
        case let .success(st):
            guard DarwinFS.isRegularFile(st), DarwinFS.identity(from: st) == expected else {
                return classifyResidue(url, status: st, writer: writer)
            }
        }
        // `AT_SYMLINK_NOFOLLOW_ANY`: a component replaced by a symlink after the proof above is
        // never followed, so the unlink cannot land outside the item-replacement directory.
        guard case .success = hooks.perform(step, .unlink, path: path, {
            DarwinFS.unlinkat(AT_FDCWD, path, flags: AT_SYMLINK_NOFOLLOW_ANY)
        }) else { return .retained(url, holding: contents(of: expected, writer: writer)) }
        return observeResidue(path, writer: writer)
    }

    private func observeResidue(_ path: String, writer: WorkspaceFileSystemIdentity?) -> ExportArtifactResidue {
        let url = WorkspaceLiteralFileURL.fileURL(path: path, isDirectory: false)
        return switch hooks.noFollowStatus(path, step: .proveRemoved) {
        case let .failure(fail) where fail.code == ENOENT: .none
        case .failure: .removalIndeterminate(url)
        case let .success(st): classifyResidue(url, status: st, writer: writer)
        }
    }

    private func cleanupOutcome(
        _ residue: ExportArtifactResidue, _ stagingURL: URL?, _ state: ExportArtifactDestinationState,
        forceReason: WorkspaceAnchoredFileSystemError? = nil, onClean: (() -> ExportArtifactWriteOutcome)? = nil
    ) -> ExportArtifactWriteOutcome {
        let removed = residue == .none && ExportArtifactWriter.removeStagingDirectory(directory, hooks: hooks)
        if forceReason == nil, residue == .none, removed, let onClean { return onClean() }
        return .indeterminate(.init(
            reason: forceReason ?? .cleanupFailed, selectedURL: selection.destinationURL, destinationState: state,
            residue: residue, stagingURL: residue == .none ? nil : stagingURL,
            itemReplacementDirectoryURL: removed ? nil : directory.url,
            unprovenDirectoryURLs: [], residueIsInPurgeableTemporaryFolder: residue != .none
        ))
    }
}

/// What one publication attempt proved about the two names it may have exchanged.
enum ExportArtifactPublication { case notPublished(ExportArtifactFailure), verified(stat), reversed, unverified }
/// What a failed staged-file preparation left behind.
enum ExportArtifactStagedEntry { case none, file(ExportArtifactStagedFile), unproven(path: String) }
private struct ExportArtifactStagingFailure: Error {
    let failure: ExportArtifactFailure
    let entry: ExportArtifactStagedEntry
}

private struct ExportArtifactApprovedPreflight {
    let proof: ExportArtifactLeafProof
    let inspection: ExportArtifactLeafInspection
    let approved: WorkspaceNoFollowFileTargetState
}

extension ExportArtifactWriter {
    static func performWrite(
        _ plan: ExportArtifactWritePlan, selection: ExportArtifactSelection,
        ownership: ExportArtifactOwnershipCheck, hooks: ExportArtifactWriterHooks
    ) -> ExportArtifactWriteOutcome {
        guard !Task.isCancelled else { return .notCommitted(.cancelled) }
        let pre: ExportArtifactApprovedPreflight
        switch approvedPreflight(selection, plan.disposition, ownership, hooks) {
        case let .success(val): pre = val
        case let .failure(fail): return .notCommitted(fail)
        }
        hooks.afterPreflight?()

        let scaffolding = observeFoundationScaffolding(selection, appPrivateRoot: plan.appPrivateRoot, hooks: hooks)
        let stagingResult = establishStagingDirectory(
            selection, proof: pre.proof, volumeIsCaseSensitive: pre.inspection.volumeIsCaseSensitive,
            appPrivateRoot: plan.appPrivateRoot, hooks: hooks
        )
        let unproven = unprovenFoundationScaffolding(scaffolding, result: stagingResult, hooks: hooks)
        let directory: ExportArtifactStagingDirectory
        switch stagingResult {
        case let .success(val) where unproven.isEmpty: directory = val
        case let .success(val):
            return refusalOutcome(
                .init(.stagingDirectoryInsideDestinationFolder, removable: val),
                selection,
                unproven,
                hooks
            )
        case let .failure(refusal):
            return refusalOutcome(refusal, selection, unproven, hooks)
        }

        let op = ExportArtifactOperation(
            selection: selection, directory: directory, approved: pre.approved,
            parentIdentity: pre.proof.parentIdentity, hooks: hooks
        )
        let mode = pre.proof.leafStatus.map { $0.st_mode & mode_t(0o777) }
        let staged: ExportArtifactStagedFile
        switch createStagedFile(plan.bytes, in: directory, displacedMode: mode, hooks: hooks) {
        case let .success(val): staged = val
        case let .failure(fail): return op.abandon(fail.failure, fail.entry)
        }
        guard !Task.isCancelled else { return op.abandon(.cancelled, .file(staged)) }
        let pub = op.coordinatedIfUbiquitous { op.publish(staged) }
        hooks.afterPublication?()
        return op.finish(pub, staged)
    }

    /// Removes the item-replacement directory only while its path names the same (empty)
    /// directory, and proves it absent. `unlinkat(AT_REMOVEDIR | AT_SYMLINK_NOFOLLOW_ANY)` never
    /// removes a non-empty directory and never follows a symlinked component.
    static func removeStagingDirectory(_ dir: ExportArtifactStagingDirectory,
                                       hooks: ExportArtifactWriterHooks) -> Bool
    {
        switch hooks.noFollowStatus(dir.path, step: .proveRemoved) {
        case let .failure(fail): return fail.code == ENOENT
        case let .success(st): guard DarwinFS.isDirectory(st),
                                     DarwinFS.identity(from: st) == dir.identity else { return false }
        }
        guard case .success = hooks.perform(.removeStagingDirectory, .rmdir, path: dir.path, {
            DarwinFS.unlinkat(AT_FDCWD, dir.path, flags: AT_REMOVEDIR | AT_SYMLINK_NOFOLLOW_ANY)
        }) else { return false }
        if case let .failure(fail) = hooks.noFollowStatus(dir.path, step: .proveRemoved) { return fail.code == ENOENT }
        return false
    }

    /// Leaf proof, disposition match, volume capabilities, then the injected ownership answer.
    /// The App inventory answers synchronously on the caller's thread, so no App state change
    /// can interleave before publication; the leaf itself is re-proven before publishing.
    private static func approvedPreflight(
        _ sel: ExportArtifactSelection, _ disposition: ExportArtifactDisposition,
        _ ownership: ExportArtifactOwnershipCheck, _ hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactApprovedPreflight, ExportArtifactFailure> {
        inspect(sel, hooks: hooks).flatMap { proof, inspection in
            let approved: WorkspaceNoFollowFileTargetState
            switch (disposition, proof.state) {
            case (.createNew, .missing): approved = .missing
            case (.createNew, .regular): return .failure(.destinationAlreadyExists)
            case let (.replaceConfirmed(ok), .regular(cur)) where ok == cur: approved = .regular(ok)
            case (.replaceConfirmed, .regular): return .failure(.destinationIdentityChanged)
            case (.replaceConfirmed, .missing): return .failure(.destinationMissing)
            }
            if let fail = volumeCapabilityFailure(sel, proof: proof, hooks: hooks) { return .failure(fail) }
            guard ownership(inspection) == .permitted else { return .failure(.ownedDestination) }
            return .success(.init(proof: proof, inspection: inspection, approved: approved))
        }
    }

    /// D5 step 2 and Q3. Exactly one staged file: `open(O_CREAT | O_EXCL | O_NOFOLLOW_ANY |
    /// O_WRONLY)` with mode `0666` (so a new leaf gets `0666 & ~umask`), the complete bytes, the
    /// displaced file's permission bits for a confirmed overwrite, then `fsync`. `O_NOFOLLOW_ANY`
    /// subsumes D5's `O_NOFOLLOW` (the kernel rejects the two together with `EINVAL`).
    private static func createStagedFile(
        _ bytes: Data, in dir: ExportArtifactStagingDirectory, displacedMode: mode_t?, hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactStagedFile, ExportArtifactStagingFailure> {
        let path = "\(dir.path)/plainsong-export-\(UUID().uuidString).tmp"
        let fd: OwnedFD
        switch hooks.perform(.createStaged, .open, path: path, {
            DarwinFS.openat(
                AT_FDCWD,
                path,
                flags: O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_WRONLY | O_CLOEXEC,
                mode: 0o666
            )
        }) {
        case let .failure(fail):
            let ref: ExportArtifactFailure = (fail.code == EPERM || fail.code == EACCES)
                ? .stagingNotPermitted(code: fail.code) : .stagingUnavailable(code: fail.code)
            return .failure(.init(failure: ref, entry: .none))
        case let .success(raw): fd = OwnedFD(rawValue: raw)
        }
        return populateStagedFile(fd.rawValue, path, bytes, displacedMode, hooks)
    }

    private static func populateStagedFile(
        _ rawFD: Int32, _ path: String, _ bytes: Data, _ displacedMode: mode_t?, _ hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactStagedFile, ExportArtifactStagingFailure> {
        guard let created = DarwinFS.fstat(rawFD) else {
            return .failure(.init(failure: .stagingUnavailable(code: errno), entry: .unproven(path: path)))
        }
        let staged = ExportArtifactStagedFile(
            path: path,
            identity: DarwinFS.identity(from: created),
            byteCount: Int64(bytes.count)
        )
        func fail(_ code: Int32,
                  _ fb: WorkspaceAnchoredFileSystemError = .unreadable)
            -> Result<ExportArtifactStagedFile, ExportArtifactStagingFailure>
        {
            .failure(.init(
                failure: .writeFailed(WorkspaceAnchoredFileSystem.writeFailure(errorNumber: code, otherwise: fb)),
                entry: .file(staged)
            ))
        }
        if case let .failure(err) = hooks.perform(
            .writeStaged,
            .write,
            path: path,
            { DarwinFS.writeAllBytesRaw(bytes, descriptor: rawFD) }
        ) {
            return fail(err.code)
        }
        if let mode = displacedMode,
           case let .failure(err) = hooks.perform(.chmodStaged, .fchmod, path: path, { Darwin.fchmod(rawFD, mode) })
        { return fail(err.code) }
        if case let .failure(err) = hooks.perform(.syncStaged, .fsync, path: path, { DarwinFS.syncDescriptor(rawFD) }) {
            return fail(err.code, .durabilityFailed)
        }
        guard let synced = DarwinFS.fstat(rawFD),
              DarwinFS.identity(from: synced) == staged.identity, Int64(synced.st_size) == staged.byteCount
        else { return .failure(.init(failure: .writeFailed(.unstable), entry: .file(staged))) }
        return .success(staged)
    }

    /// A refused staging directory is removed (only while empty and identity-matched) or
    /// reported by exact path; a returned path whose absence was never proven is always reported.
    private static func refusalOutcome(
        _ refusal: ExportArtifactStagingRefusal, _ sel: ExportArtifactSelection,
        _ unproven: [URL], _ hooks: ExportArtifactWriterHooks
    ) -> ExportArtifactWriteOutcome {
        let dirURL = refusal.reportedURL
            ?? refusal.removableDirectory.flatMap { removeStagingDirectory($0, hooks: hooks) ? nil : $0.url }
        guard dirURL != nil || !unproven.isEmpty else { return .notCommitted(refusal.failure) }
        return .indeterminate(.init(
            reason: .cleanupFailed, selectedURL: sel.destinationURL, destinationState: .provenUnchanged,
            residue: .none, stagingURL: nil, itemReplacementDirectoryURL: dirURL,
            unprovenDirectoryURLs: unproven, residueIsInPurgeableTemporaryFolder: false
        ))
    }
}
