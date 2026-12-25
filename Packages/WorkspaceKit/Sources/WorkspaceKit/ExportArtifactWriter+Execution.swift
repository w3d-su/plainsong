import Darwin
import Foundation

struct ExportArtifactWritePlan {
    let bytes: Data
    let disposition: ExportArtifactDisposition
    let appPrivateRoot: URL?
}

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

    func classifier(writer: WorkspaceFileSystemIdentity?) -> ExportArtifactResidueClassifier {
        .init(approvedIdentity: approvedIdentity, writerIdentity: writer)
    }
}

private enum ExportArtifactPublication {
    case notPublished(ExportArtifactFailure), verified(stat), reversed, unverified
}

private struct ExportArtifactCleanup {
    let residue: ExportArtifactResidue
    let stagingURL: URL?
    let directoryURL: URL?
    var isClean: Bool {
        residue == .none && directoryURL == nil
    }
}

extension ExportArtifactWriter {
    static func performWrite(
        _ plan: ExportArtifactWritePlan,
        selection: ExportArtifactSelection,
        ownership: ExportArtifactOwnershipCheck,
        hooks: ExportArtifactWriterHooks
    ) -> ExportArtifactWriteOutcome {
        guard !Task.isCancelled else { return .notCommitted(.cancelled) }
        let preflight: ExportArtifactPreflight
        let approved: WorkspaceNoFollowFileTargetState
        switch approvedPreflight(selection, disposition: plan.disposition, ownership: ownership, hooks: hooks) {
        case let .success(val): (preflight, approved) = val
        case let .failure(fail): return .notCommitted(fail)
        }
        hooks.afterPreflight?()

        let scaffolding = observeFoundationScaffolding(selection, appPrivateRoot: plan.appPrivateRoot, hooks: hooks)
        let stagingResult = establishStagingDirectory(
            selection, preflight: preflight, appPrivateRoot: plan.appPrivateRoot, hooks: hooks
        )
        let unproven = unprovenFoundationScaffolding(scaffolding, result: stagingResult, hooks: hooks)
        let directory: ExportArtifactStagingDirectory
        switch stagingResult {
        case let .success(val) where unproven.isEmpty: directory = val
        case let .success(val):
            return refusalOutcome(
                .init(failure: .stagingDirectoryInsideDestinationFolder, removableDirectory: val, reportedURL: nil),
                selection: selection, unproven: unproven, hooks: hooks
            )
        case let .failure(refusal):
            return refusalOutcome(refusal, selection: selection, unproven: unproven, hooks: hooks)
        }

        let op = ExportArtifactOperation(
            selection: selection, directory: directory, approved: approved,
            parentIdentity: preflight.proof.parentIdentity, hooks: hooks
        )
        let displacedMode = preflight.proof.leafStatus.map { $0.st_mode & mode_t(0o777) }
        let staged: ExportArtifactStagedFile
        switch createStagedFile(plan.bytes, in: directory, displacedMode: displacedMode, hooks: hooks) {
        case let .success(val): staged = val
        case let .failure(fail): return abandon(op, failure: fail.failure, entry: fail.entry)
        }
        guard !Task.isCancelled else { return abandon(op, failure: .cancelled, entry: .file(staged)) }
        let pub = coordinatedIfUbiquitous(op) { publish(op, staged: staged) }
        hooks.afterPublication?()
        return finish(op, publication: pub, staged: staged)
    }

    private static func approvedPreflight(
        _ sel: ExportArtifactSelection,
        disposition: ExportArtifactDisposition,
        ownership: ExportArtifactOwnershipCheck,
        hooks: ExportArtifactWriterHooks
    ) -> Result<(ExportArtifactPreflight, WorkspaceNoFollowFileTargetState), ExportArtifactFailure> {
        inspect(sel, hooks: hooks).flatMap { pre in
            let approved: WorkspaceNoFollowFileTargetState
            switch (disposition, pre.proof.state) {
            case (.createNew, .missing): approved = .missing
            case (.createNew, .regular): return .failure(.destinationAlreadyExists)
            case let (.replaceConfirmed(ok), .regular(cur)) where ok == cur: approved = .regular(ok)
            case (.replaceConfirmed, .regular): return .failure(.destinationIdentityChanged)
            case (.replaceConfirmed, .missing): return .failure(.destinationMissing)
            }
            if let fail = volumeCapabilityFailure(sel, proof: pre.proof, hooks: hooks) { return .failure(fail) }
            guard ownership(pre.inspection) == .permitted else { return .failure(.ownedDestination) }
            return .success((pre, approved))
        }
    }

    private static func createStagedFile(
        _ bytes: Data,
        in dir: ExportArtifactStagingDirectory,
        displacedMode: mode_t?,
        hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactStagedFile, ExportArtifactStagingFailure> {
        let path = "\(dir.path)/plainsong-export-\(UUID().uuidString).tmp"
        let fd: OwnedFD
        switch hooks.perform(.createStaged, .open, path: path, {
            path.withCStringPreservingErrno {
                Darwin.open($0, O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_WRONLY | O_CLOEXEC, 0o666)
            }
        }) {
        case let .failure(fail):
            let ref: ExportArtifactFailure = (fail.code == EPERM || fail.code == EACCES)
                ? .stagingNotPermitted(code: fail.code) : .stagingUnavailable(code: fail.code)
            return .failure(.init(failure: ref, entry: .none))
        case let .success(raw): fd = OwnedFD(rawValue: raw)
        }
        return populateStagedFile(
            rawFD: fd.rawValue, path: path, bytes: bytes, displacedMode: displacedMode, hooks: hooks
        )
    }

    private static func populateStagedFile(
        rawFD: Int32,
        path: String,
        bytes: Data,
        displacedMode: mode_t?,
        hooks: ExportArtifactWriterHooks
    ) -> Result<ExportArtifactStagedFile, ExportArtifactStagingFailure> {
        var created = stat()
        guard Darwin.fstat(rawFD, &created) == 0 else {
            return .failure(.init(failure: .stagingUnavailable(code: errno), entry: .unproven(path: path)))
        }
        let staged = ExportArtifactStagedFile(
            path: path, identity: DarwinFS.identity(from: created), byteCount: Int64(bytes.count)
        )
        if case let .failure(fail) = hooks
            .perform(.writeStaged, .write, path: path, { writeAllRaw(bytes, to: rawFD) })
        {
            let reason = WorkspaceAnchoredFileSystem.writeFailure(errorNumber: fail.code, otherwise: .unreadable)
            return .failure(.init(failure: .writeFailed(reason), entry: .file(staged)))
        }
        if let mode = displacedMode,
           case let .failure(fail) = hooks.perform(.chmodStaged, .fchmod, path: path, { Darwin.fchmod(rawFD, mode) })
        {
            let reason = WorkspaceAnchoredFileSystem.writeFailure(errorNumber: fail.code, otherwise: .unreadable)
            return .failure(.init(failure: .writeFailed(reason), entry: .file(staged)))
        }
        if case let .failure(fail) = hooks
            .perform(.syncStaged, .fsync, path: path, { DarwinFS.syncDescriptor(rawFD) })
        {
            let reason = WorkspaceAnchoredFileSystem.writeFailure(errorNumber: fail.code, otherwise: .durabilityFailed)
            return .failure(.init(failure: .writeFailed(reason), entry: .file(staged)))
        }
        var synced = stat()
        guard Darwin.fstat(rawFD, &synced) == 0,
              DarwinFS.identity(from: synced) == staged.identity,
              Int64(synced.st_size) == staged.byteCount
        else { return .failure(.init(failure: .writeFailed(.unstable), entry: .file(staged))) }
        return .success(staged)
    }

    private static func writeAllRaw(_ bytes: Data, to fd: Int32) -> Int32 {
        bytes.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return 0 }
            var offset = 0
            while offset < buf.count {
                let written = Darwin.write(fd, base.advanced(by: offset), buf.count - offset)
                if written < 0 { if errno == EINTR { continue }; return -1 }
                guard written > 0 else { errno = EIO; return -1 }
                offset += written
            }
            return 0
        }
    }

    private static func coordinatedIfUbiquitous(
        _ op: ExportArtifactOperation, _ run: () -> ExportArtifactPublication
    ) -> ExportArtifactPublication {
        let sel = op.selection; let hooks = op.hooks
        guard hooks.ubiquitous(sel.leafURL) || hooks.ubiquitous(sel.parentURL) else { return run() }
        guard case .success = hooks.perform(.coordinate, .coordinate, path: sel.leafPath, { 0 }) else {
            return .notPublished(.coordinationFailed)
        }
        var pub: ExportArtifactPublication?
        var coordErr: NSError?
        let requested = stripPrivateSystemAlias(sel.destinationURL.path(percentEncoded: false))
        hooks.makeFileCoordinator().coordinate(
            writingItemAt: sel.destinationURL, options: .forReplacing, error: &coordErr
        ) { url in
            let actual = stripPrivateSystemAlias(url.path(percentEncoded: false))
            guard url.isFileURL, actual.utf8.elementsEqual(requested.utf8) else {
                pub = .notPublished(.namespaceChanged)
                return
            }
            pub = run()
        }
        return pub ?? .notPublished(.coordinationFailed)
    }

    private static func stripPrivateSystemAlias(_ path: String) -> String {
        for prefix in ["/private/var/", "/private/tmp/", "/private/etc/"] where path.utf8.starts(with: prefix.utf8) {
            let tail = path.utf8.dropFirst("/private".utf8.count)
            return String(bytes: tail, encoding: .utf8) ?? path
        }
        return path
    }

    private static func publish(
        _ op: ExportArtifactOperation, staged: ExportArtifactStagedFile
    ) -> ExportArtifactPublication {
        let sel = op.selection; let hooks = op.hooks
        hooks.beforeStep?(.reproveLeaf)
        if hooks.injectedFailure?(.reproveLeaf) != nil { return .notPublished(.namespaceChanged) }
        switch proveLeaf(sel, hooks: hooks) {
        case let .failure(fail): return .notPublished(fail)
        case let .success(proof):
            guard proof.parentIdentity == op.parentIdentity else { return .notPublished(.namespaceChanged) }
            guard proof.state == op.approved else { return .notPublished(.destinationIdentityChanged) }
        }
        let flags = UInt32((op.isExclusive ? RENAME_EXCL : RENAME_SWAP) | RENAME_NOFOLLOW_ANY)
        switch hooks.perform(.publish, .rename, path: sel.leafPath, {
            staged.path.withCStringPreservingErrno { src in
                sel.leafPath.withCStringPreservingErrno { dst in
                    Darwin.renameatx_np(AT_FDCWD, src, AT_FDCWD, dst, flags)
                }
            }
        }) {
        case let .failure(fail):
            return .notPublished(publishFailure(for: fail.code, isExclusive: op.isExclusive))
        case .success:
            return postflight(op, staged: staged)
        }
    }

    private static func publishFailure(for code: Int32, isExclusive: Bool) -> ExportArtifactFailure {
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

    private static func postflight(
        _ op: ExportArtifactOperation, staged: ExportArtifactStagedFile
    ) -> ExportArtifactPublication {
        let leaf = op.hooks.noFollowStatus(op.selection.leafPath, step: .postflight)
        let displaced = op.hooks.noFollowStatus(staged.path, step: .postflight)
        let stagedOK: Bool = if op.isExclusive {
            if case let .failure(fail) = displaced { fail.code == ENOENT } else { false }
        } else { holds(displaced, op.approvedIdentity) }
        if case let .success(st) = leaf, holds(leaf, staged.identity), Int64(st.st_size) == staged.byteCount, stagedOK {
            return .verified(st)
        }
        guard !op.isExclusive else { return .unverified }
        let hooks = op.hooks; let leafPath = op.selection.leafPath
        guard holds(hooks.noFollowStatus(leafPath, step: .twoNameProof), staged.identity),
              holds(hooks.noFollowStatus(staged.path, step: .twoNameProof), op.approvedIdentity)
        else { return .unverified }
        guard case .success = hooks.perform(.reverseSwap, .rename, path: leafPath, {
            staged.path.withCStringPreservingErrno { src in
                leafPath.withCStringPreservingErrno { dst in
                    Darwin.renameatx_np(AT_FDCWD, src, AT_FDCWD, dst, UInt32(RENAME_SWAP | RENAME_NOFOLLOW_ANY))
                }
            }
        }) else { return .unverified }
        guard holds(hooks.noFollowStatus(leafPath, step: .reversalProof), op.approvedIdentity),
              holds(hooks.noFollowStatus(staged.path, step: .reversalProof), staged.identity)
        else { return .unverified }
        return .reversed
    }

    private static func holds(
        _ obs: Result<stat, ExportArtifactSyscallFailure>, _ id: WorkspaceFileSystemIdentity?
    ) -> Bool {
        guard let id, case let .success(st) = obs else { return false }
        return DarwinFS.isRegularFile(st) && DarwinFS.identity(from: st) == id
    }

    private static func refusalOutcome(
        _ refusal: ExportArtifactStagingRefusal, selection: ExportArtifactSelection,
        unproven: [URL], hooks: ExportArtifactWriterHooks
    ) -> ExportArtifactWriteOutcome {
        let dirURL: URL? = if let reported = refusal.reportedURL {
            reported
        } else if let rem = refusal.removableDirectory, !removeStagingDirectory(rem, hooks: hooks) {
            rem.url
        } else {
            nil
        }
        guard dirURL != nil || !unproven.isEmpty else { return .notCommitted(refusal.failure) }
        return .indeterminate(.init(
            reason: .cleanupFailed, selectedURL: selection.destinationURL, destinationState: .provenUnchanged,
            residue: .none, stagingURL: nil, itemReplacementDirectoryURL: dirURL,
            unprovenDirectoryURLs: unproven, residueIsInPurgeableTemporaryFolder: false
        ))
    }

    private static func abandon(
        _ op: ExportArtifactOperation, failure: ExportArtifactFailure, entry: ExportArtifactStagedEntry
    ) -> ExportArtifactWriteOutcome {
        let residue: ExportArtifactResidue
        let stagingURL: URL?
        switch entry {
        case .none:
            residue = .none; stagingURL = nil
        case let .file(staged):
            residue = removeEntry(
                staged.path, expected: staged.identity, step: .unlinkStaged,
                classifier: op.classifier(writer: staged.identity), hooks: op.hooks
            )
            stagingURL = staged.url
        case let .unproven(path):
            let url = WorkspaceLiteralFileURL.fileURL(path: path, isDirectory: false)
            return indeterminate(
                op, reason: .cleanupFailed, state: .provenUnchanged,
                cleanUp(op, residue: .removalIndeterminate(url), stagingURL: url)
            )
        }
        let cleanup = cleanUp(op, residue: residue, stagingURL: stagingURL)
        return cleanup.isClean
            ? .notCommitted(failure)
            : indeterminate(op, reason: .cleanupFailed, state: .provenUnchanged, cleanup)
    }

    private static func finish(
        _ op: ExportArtifactOperation, publication: ExportArtifactPublication, staged: ExportArtifactStagedFile
    ) -> ExportArtifactWriteOutcome {
        let classifier = op.classifier(writer: staged.identity)
        switch publication {
        case let .notPublished(fail): return abandon(op, failure: fail, entry: .file(staged))
        case let .verified(st):
            let res = op.approvedIdentity.map {
                removeEntry(staged.path, expected: $0, step: .unlinkDisplaced, classifier: classifier, hooks: op.hooks)
            } ?? .none
            let cleanup = cleanUp(op, residue: res, stagingURL: staged.url)
            return cleanup.isClean
                ? .committed(.init(selectedURL: op.selection.destinationURL, metadata: DarwinFS.metadata(from: st)))
                : indeterminate(op, reason: .cleanupFailed, state: .holdsWriterBytes, cleanup)
        case .reversed:
            let res = removeEntry(
                staged.path, expected: staged.identity, step: .unlinkStaged, classifier: classifier, hooks: op.hooks
            )
            let cleanup = cleanUp(op, residue: res, stagingURL: staged.url)
            return cleanup.isClean
                ? .notCommitted(.namespaceChanged)
                : indeterminate(op, reason: .cleanupFailed, state: .provenUnchanged, cleanup)
        case .unverified:
            let res = observeResidue(staged.path, classifier: classifier, hooks: op.hooks)
            return indeterminate(
                op, reason: .namespaceChanged, state: .unknown,
                cleanUp(op, residue: res, stagingURL: staged.url)
            )
        }
    }

    private static func removeEntry(
        _ path: String, expected: WorkspaceFileSystemIdentity, step: ExportArtifactWriterStep,
        classifier: ExportArtifactResidueClassifier, hooks: ExportArtifactWriterHooks
    ) -> ExportArtifactResidue {
        let url = WorkspaceLiteralFileURL.fileURL(path: path, isDirectory: false)
        switch hooks.noFollowStatus(path, step: .proveRemoved) {
        case let .failure(fail) where fail.code == ENOENT: return .none
        case .failure: return .removalIndeterminate(url)
        case let .success(st):
            guard DarwinFS.isRegularFile(st), DarwinFS.identity(from: st) == expected else {
                return classifier.residue(url, status: st)
            }
        }
        guard case .success = hooks.perform(step, .unlink, path: path, {
            path.withCStringPreservingErrno { Darwin.unlinkat(AT_FDCWD, $0, AT_SYMLINK_NOFOLLOW_ANY) }
        }) else { return .retained(url, holding: classifier.contents(of: expected)) }
        return observeResidue(path, classifier: classifier, hooks: hooks)
    }

    private static func observeResidue(
        _ path: String, classifier: ExportArtifactResidueClassifier, hooks: ExportArtifactWriterHooks
    ) -> ExportArtifactResidue {
        let url = WorkspaceLiteralFileURL.fileURL(path: path, isDirectory: false)
        switch hooks.noFollowStatus(path, step: .proveRemoved) {
        case let .failure(fail) where fail.code == ENOENT: return .none
        case .failure: return .removalIndeterminate(url)
        case let .success(st): return classifier.residue(url, status: st)
        }
    }

    private static func cleanUp(
        _ op: ExportArtifactOperation, residue: ExportArtifactResidue, stagingURL: URL?
    ) -> ExportArtifactCleanup {
        let removed = residue == .none && removeStagingDirectory(op.directory, hooks: op.hooks)
        return .init(
            residue: residue,
            stagingURL: residue == .none ? nil : stagingURL,
            directoryURL: removed ? nil : op.directory.url
        )
    }

    private static func indeterminate(
        _ op: ExportArtifactOperation, reason: WorkspaceAnchoredFileSystemError,
        state: ExportArtifactDestinationState, _ cleanup: ExportArtifactCleanup
    ) -> ExportArtifactWriteOutcome {
        .indeterminate(.init(
            reason: reason, selectedURL: op.selection.destinationURL, destinationState: state,
            residue: cleanup.residue, stagingURL: cleanup.stagingURL, itemReplacementDirectoryURL: cleanup.directoryURL,
            unprovenDirectoryURLs: [], residueIsInPurgeableTemporaryFolder: cleanup.residue != .none
        ))
    }
}
