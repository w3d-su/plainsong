import Foundation
import MarkdownCore
import WorkspaceKit

enum WorkspaceReloadRetry: Error {
    case documentStateChanged
}

// swiftlint:disable:next type_name
enum PreparedWorkspaceReloadCurrentDocumentDisposition {
    case present(nodeID: WorkspaceFileNode.ID)
    /// In this folder, but not in the tree: a hidden file, for example.
    case presentWithoutRow
    case missing(session: DocumentSession, key: URL)
    case unrelated
}

struct WorkspaceReloadCurrentSessionState: Equatable {
    let version: Int
    let fileURL: URL?
    let fileKind: FileKind
    let isDirty: Bool
    let isUneditedCleanDetach: Bool
    let stateURL: URL?
    let binding: AnchoredWorkspaceSessionFileBinding?
    let indeterminateWrite: WorkspaceIndeterminateFileWrite?
    let indeterminateContext: IndeterminateSessionWriteContext?
    let isDetached: Bool
    let pendingExternalText: String?
    let pendingExternalVersion: ObservedRetainedFileVersion?
    let lastKnownDiskHash: String?
    let lastKnownDiskModificationDate: Date?
    let externalChangeURL: URL?
    let missingFileURL: URL?

    static func == (lhs: Self, rhs: Self) -> Bool {
        exactPathMatches(lhs.fileURL, rhs.fileURL)
            && lhs.fileKind == rhs.fileKind
            && lhs.isDirty == rhs.isDirty
            && lhs.isUneditedCleanDetach == rhs.isUneditedCleanDetach
            && exactPathMatches(lhs.stateURL, rhs.stateURL)
            && lhs.binding == rhs.binding
            && lhs.indeterminateWrite == rhs.indeterminateWrite
            && lhs.indeterminateContext == rhs.indeterminateContext
            && lhs.isDetached == rhs.isDetached
            && exactTextMatches(lhs.pendingExternalText, rhs.pendingExternalText)
            && lhs.pendingExternalVersion == rhs.pendingExternalVersion
            && lhs.lastKnownDiskHash == rhs.lastKnownDiskHash
            && lhs.lastKnownDiskModificationDate == rhs.lastKnownDiskModificationDate
            && exactPathMatches(lhs.externalChangeURL, rhs.externalChangeURL)
            && exactPathMatches(lhs.missingFileURL, rhs.missingFileURL)
    }

    private static func exactPathMatches(_ lhs: URL?, _ rhs: URL?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.isFileURL && rhs.isFileURL
            && lhs.path(percentEncoded: false).utf8.elementsEqual(rhs.path(percentEncoded: false).utf8)
    }

    private static func exactTextMatches(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case let (lhs?, rhs?): ExactSourceText.matches(lhs, rhs)
        case (nil, nil): true
        default: false
        }
    }
}

@MainActor
extension AppState {
    func scheduleWorkspaceReload(root: URL, selectFirstIfNeeded: Bool, errorTitle: String) {
        let generation = advanceWorkspaceGeneration()
        let scanner = registry.directoryScanner
        let pruning = workspaceScanPruning(root: root)
        workspaceRootContext.workspaceWatcher?.setEventPathFilter(
            WorkspaceEventPathFilter(rootURL: root, pruning: pruning)
        )
        workspaceRootContext.workspaceReloadTask?.cancel()

        let context = workspaceRootContext
        workspaceRootContext.workspaceReloadTask = Task { @MainActor [weak self, weak context, scanner] in
            do {
                let capture = try await scanner.snapshotCapture(root: root, pruning: pruning)
                while let context, !Task.isCancelled, context.workspaceGeneration == generation {
                    guard let facade = context.facades.first ?? self,
                          facade.workspaceRootContext === context
                    else { return }
                    do {
                        try await facade.reloadWorkspaceCapture(
                            root: root, scanner: scanner, initialCapture: capture,
                            generation: generation, selectFirstIfNeeded: selectFirstIfNeeded && facade === self
                        )
                        return
                    } catch is CancellationError {
                        guard facade.workspaceRootContext !== context || facade.workspaceRootURL == nil else { return }
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                // The window that asked for the scan shows the alert, unless it has left the folder since.
                let asking: AppState? = context?.facades.first { $0 === self }
                guard let context, let facade = asking ?? context.facades.first ?? self,
                      facade.workspaceRootContext === context,
                      facade.isCurrentWorkspaceReload(root: root, generation: generation)
                else { return }
                // The folder stays registered, so its windows never split. Opening it again scans it again.
                if context.workspaceSnapshot == nil { context.workspaceReloadTask = nil }
                facade.present(error, title: errorTitle)
            }
        }
    }

    /// Direct callers receive their own generation so a slower scan cannot apply stale state.
    func reloadWorkspaceTree(root: URL, selectFirstIfNeeded: Bool) async throws {
        let generation = advanceWorkspaceGeneration()
        let capture = try await registry.directoryScanner.snapshotCapture(
            root: root, pruning: workspaceScanPruning(root: root)
        )
        try await reloadWorkspaceCapture(
            root: root, scanner: registry.directoryScanner, initialCapture: capture,
            generation: generation, selectFirstIfNeeded: selectFirstIfNeeded
        )
    }

    func reloadWorkspaceCapture(
        root: URL, scanner: any WorkspaceDirectoryScanning,
        initialCapture: WorkspaceDirectorySnapshotCapture, generation: UInt64, selectFirstIfNeeded: Bool
    ) async throws {
        var shouldSelectFirst = selectFirstIfNeeded
        var capture = initialCapture
        while true {
            guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }
            do {
                try await applyWorkspaceReload(
                    root: root, capture: capture, generation: generation, selectFirstIfNeeded: shouldSelectFirst
                )
                return
            } catch WorkspaceReloadRetry.documentStateChanged {
                // The same reload still owns this generation. Re-capture and prepare
                // against the user's newest session instead of leaving readiness fenced.
                shouldSelectFirst = false
                guard isCurrentWorkspaceReload(root: root, generation: generation) else { throw CancellationError() }
                capture = try await scanner.snapshotCapture(root: root, pruning: workspaceScanPruning(root: root))
            }
        }
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func workspaceScanPruning(root: URL) -> WorkspaceScanPruning {
        guard !sharedWorkspaceFacades.contains(where: \.windowState.showAllFiles) else { return .none }
        let knownAuthority: WorkspaceFileSystemRootAuthority? =
            if let installed = workspaceRootContext.workspaceSearchRootAuthority,
            exactFileURLSpellingMatches(installed.originalRootURL, root) {
                installed
            } else if let registered = workspaceRootContext.registrationAuthority,
                      exactFileURLSpellingMatches(registered.originalRootURL, root)
            {
                registered
            } else {
                nil
            }
        let rawRootSpellings: Set<String> = if let knownAuthority {
            Set([
                root.standardizedFileURL.path(percentEncoded: false),
                knownAuthority.originalRootURL.standardizedFileURL.path(percentEncoded: false),
                knownAuthority.canonicalRootURL.standardizedFileURL.path(percentEncoded: false),
            ])
        } else {
            Self.pathSpellings(of: root)
        }
        let rootPrefixes = Set(rawRootSpellings.map { $0.hasSuffix("/") ? $0 : $0 + "/" })
        func namesScannedRoot(_ authority: WorkspaceFileSystemRootAuthority) -> Bool {
            if authority == knownAuthority { return true }
            return [authority.originalRootURL, authority.canonicalRootURL].contains { url in
                let path = url.standardizedFileURL.path(percentEncoded: false)
                return rootPrefixes.contains(path.hasSuffix("/") ? path : path + "/")
            }
        }
        let installedAuthority = workspaceRootContext.workspaceSearchRootAuthority.flatMap {
            namesScannedRoot($0) ? $0 : nil
        }
        var retained: Set<String> = []
        for session in registry.sessions(from: [.windowDocuments, .warmCache]) {
            if let location = retainedAnchoredSessionLocation(for: session) {
                if namesScannedRoot(location.rootAuthority) { retained.insert(location.relativePath) }
                continue
            }
            guard let fileURL = sessionStateURL(for: session) else { continue }
            if let installedAuthority, let rel = try? installedAuthority.relativePath(forFileURL: fileURL) {
                retained.insert(rel)
                continue
            }
            let spellings: Set<String> =
                if case let .proven(proof)? = registry.table[session: ObjectIdentifier(session)]
                        .unanchoredOwnershipProof
                {
                    Set([
                        fileURL.standardizedFileURL.path(percentEncoded: false),
                        proof.location.fileURL.standardizedFileURL.path(percentEncoded: false),
                    ])
                } else {
                    Self.pathSpellings(of: fileURL)
                }
            for filePath in spellings {
                for rootPrefix in rootPrefixes where filePath.hasPrefix(rootPrefix) {
                    retained.insert(String(filePath.dropFirst(rootPrefix.count)))
                }
            }
        }
        return .ignoredDirectories(retaining: retained)
    }

    /// Gives the watcher the current pruning, so a document just opened inside an ignored
    /// directory keeps receiving its external changes before the next rescan.
    func refreshWorkspaceWatcherEventFilter() {
        guard let workspaceRootURL, let watcher = workspaceRootContext.workspaceWatcher else { return }
        watcher.setEventPathFilter(
            WorkspaceEventPathFilter(rootURL: workspaceRootURL, pruning: workspaceScanPruning(root: workspaceRootURL))
        )
    }

    /// `url`'s standardized and symlink-resolved paths.
    static func pathSpellings(of url: URL) -> Set<String> {
        Set([url.standardizedFileURL, url.resolvingSymlinksInPath()].map { $0.path(percentEncoded: false) })
    }

    func advanceWorkspaceGeneration() -> UInt64 {
        let facades = sharedWorkspaceFacades
        for facade in facades {
            facade.retainActiveWorkspaceSearchRefreshIntent()
            facade.invalidateWorkspaceSearchForWorkspaceGenerationAdvance()
        }
        precondition(workspaceRootContext.workspaceGeneration < .max, "Workspace generation exhausted")
        workspaceRootContext.workspaceGeneration += 1
        for facade in facades {
            facade.rebindPendingWorkspaceSearchUIResumeAfterGenerationAdvance()
        }
        return workspaceRootContext.workspaceGeneration
    }

    func retainActiveWorkspaceSearchRefreshIntent() {
        guard let query = windowState.workspaceSearchState.activeQuery,
              let rootAuthority = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceSearchAuthorityMatchesCurrentRoot(rootAuthority),
              let rootURL = workspaceRootURL
        else { return }
        windowState.workspaceSearchRefreshIntent = WorkspaceSearchRefreshIntent(
            query: query, rootURL: rootURL, rootExpectation: rootAuthority.directoryMutationExpectation
        )
    }

    func workspaceReloadCurrentSessionState() -> WorkspaceReloadCurrentSessionState {
        let session = shownSession
        let id = ObjectIdentifier(session)
        let stateURL = sessionStateURL(for: session)
        let urlRecord = stateURL.map { registry.table[url: $0] }
        let isDetached = urlRecord?.isDetached ?? false
        let isUneditedCleanDetach = isDetached
            && stateURL.map { isUneditedSinceCleanDetach(session, at: $0) } == true
        let sessionRecord = registry.table[session: id]
        return WorkspaceReloadCurrentSessionState(
            version: session.version, fileURL: session.fileURL, fileKind: session.fileKind,
            isDirty: session.isDirty, isUneditedCleanDetach: isUneditedCleanDetach, stateURL: stateURL,
            binding: sessionRecord.anchoredFileBinding, indeterminateWrite: sessionRecord.indeterminateWrite,
            indeterminateContext: sessionRecord.indeterminateWriteContext, isDetached: isDetached,
            pendingExternalText: urlRecord?.pendingExternalText,
            pendingExternalVersion: urlRecord?.pendingExternalFileVersion,
            lastKnownDiskHash: urlRecord?.lastKnownDiskHash,
            lastKnownDiskModificationDate: urlRecord?.lastKnownDiskModificationDate,
            externalChangeURL: windowState.externalChangePrompt?.fileURL,
            missingFileURL: windowState.missingFilePrompt?.fileURL
        )
    }

    func isCurrentWorkspaceReload(root: URL, generation: UInt64) -> Bool {
        !Task.isCancelled
            && workspaceRootContext.workspaceGeneration == generation
            && workspaceRootURL.map { exactFileURLSpellingMatches($0, root) } == true
    }

    func editableWorkspaceNodes(in root: WorkspaceFileNode) -> [WorkspaceFileNode] {
        var result: [WorkspaceFileNode] = root.isEditableMarkdown ? [root] : []
        for child in root.children {
            result.append(contentsOf: editableWorkspaceNodes(in: child))
        }
        return result
    }
}
