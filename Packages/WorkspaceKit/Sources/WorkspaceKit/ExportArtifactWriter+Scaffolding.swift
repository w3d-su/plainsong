import Darwin
import Foundation
import WorkspaceCore

struct ExportArtifactScaffolding {
    enum Obs { case absent, identity(WorkspaceFileSystemIdentity), unobservable }
    let path: String
    let before: Obs
}

struct ExportArtifactCleanup {
    let residue: ExportArtifactResidue
    let stagingURL: URL?
    let directoryURL: URL?
    var isClean: Bool {
        residue == .none && directoryURL == nil
    }
}

extension ExportArtifactWriter {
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

    static func removeStagingDirectory(
        _ dir: ExportArtifactStagingDirectory,
        hooks: ExportArtifactWriterHooks
    ) -> Bool {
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

    static func refusalOutcome(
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

    static func abandon(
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

    static func removeEntry(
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

    static func observeResidue(
        _ path: String, classifier: ExportArtifactResidueClassifier, hooks: ExportArtifactWriterHooks
    ) -> ExportArtifactResidue {
        let url = WorkspaceLiteralFileURL.fileURL(path: path, isDirectory: false)
        switch hooks.noFollowStatus(path, step: .proveRemoved) {
        case let .failure(fail) where fail.code == ENOENT: return .none
        case .failure: return .removalIndeterminate(url)
        case let .success(st): return classifier.residue(url, status: st)
        }
    }

    static func cleanUp(
        _ op: ExportArtifactOperation, residue: ExportArtifactResidue, stagingURL: URL?
    ) -> ExportArtifactCleanup {
        let removed = residue == .none && removeStagingDirectory(op.directory, hooks: op.hooks)
        return .init(
            residue: residue,
            stagingURL: residue == .none ? nil : stagingURL,
            directoryURL: removed ? nil : op.directory.url
        )
    }

    static func indeterminate(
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
