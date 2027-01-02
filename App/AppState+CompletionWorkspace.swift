import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
protocol WorkspaceSearchStreamProviding {
    func events(for request: WorkspaceSearchRequest) -> AsyncStream<WorkspaceSearchEvent>
}

extension WorkspaceSearchService: WorkspaceSearchStreamProviding {}

struct WorkspaceSearchState: Equatable {
    enum Phase: Equatable {
        case idle, debouncing, searching, completed
        case validationFailure(WorkspaceSearchValidationError)
        case serviceFailure(WorkspaceSearchServiceFailure)
    }

    var activeQuery: TextSearchQuery?
    var queryGeneration: UInt64
    var activeContext: WorkspaceSearchContext?
    var phase: Phase
    var fileResults: [WorkspaceSearchFileResult]
    var skippedFiles: [WorkspaceSearchSkippedFile]
    var progress: WorkspaceSearchProgress?
    var summary: WorkspaceSearchSummary?

    init(
        activeQuery: TextSearchQuery? = nil, queryGeneration: UInt64 = 0,
        activeContext: WorkspaceSearchContext? = nil, phase: Phase = .idle,
        fileResults: [WorkspaceSearchFileResult] = [], skippedFiles: [WorkspaceSearchSkippedFile] = [],
        progress: WorkspaceSearchProgress? = nil, summary: WorkspaceSearchSummary? = nil
    ) {
        self.activeQuery = activeQuery
        self.queryGeneration = queryGeneration
        self.activeContext = activeContext
        self.phase = phase
        self.fileResults = fileResults
        self.skippedFiles = skippedFiles
        self.progress = progress
        self.summary = summary
    }

    var isTruncated: Bool {
        summary?.isTruncated == true || fileResults.contains(where: \.isTruncated)
    }

    var isGloballyTruncated: Bool {
        summary?.isGloballyTruncated == true
    }

    var truncatedFilePaths: [String] {
        summary?.truncatedFilePaths ?? fileResults.filter(\.isTruncated).map(\.relativePath)
    }
}

/// Workspace-derived completion metadata for one installed capture and current file.
/// `base == nil` records that the capture could not supply paths (an entry escaped the root).
struct CompletionWorkspaceBaseCache {
    let captureGeneration: UInt64
    let currentFileLocation: WorkspaceFileSystemLocation
    let base: CompletionWorkspaceBase?
}

enum CompletionWorkspaceBaseLookup: Sendable { case cached(CompletionWorkspaceBase?), uncached }
enum ComputedCompletionWorkspaceBase: Sendable { case computed(CompletionWorkspaceBase?), notComputed }

/// Off-main half of `AppState.scheduleCompletionWorkspaceRefresh`.
enum CompletionWorkspaceRefresh {
    /// Builds completion metadata, reading the workspace only when `baseLookup` has no
    /// base for this capture and file. The second value is the base to cache, if one was read.
    /// `currentFileLocation` carries the root authority; `nil` means no workspace capture
    /// (or a current file outside it).
    static func workspace(
        currentFileLocation: WorkspaceFileSystemLocation?, snapshot: WorkspaceFileSnapshot?,
        fileURL: URL?, text: String, baseLookup: CompletionWorkspaceBaseLookup
    ) -> (CompletionWorkspace, ComputedCompletionWorkspaceBase) {
        let provider = CompletionWorkspaceProvider()
        guard let currentFileLocation, let snapshot else {
            let ws = (try? provider.workspace(rootURL: nil, currentFileURL: fileURL, currentText: text, tree: nil))
                ?? CompletionWorkspace(currentFilePath: fileURL?.lastPathComponent, currentFileHeadingAnchors: [])
            return (ws, .notComputed)
        }
        let (base, computed): (CompletionWorkspaceBase?, ComputedCompletionWorkspaceBase)
        switch baseLookup {
        case let .cached(cached): (base, computed) = (cached, .notComputed)
        case .uncached:
            let computedBase = try? provider.workspaceBase(
                rootAuthority: currentFileLocation.rootAuthority, currentFileLocation: currentFileLocation,
                snapshot: snapshot
            )
            (base, computed) = (computedBase, .computed(computedBase))
        }
        guard let base else {
            return (
                CompletionWorkspace(currentFilePath: currentFileLocation.fileURL.lastPathComponent,
                                    currentFileHeadingAnchors: []),
                computed
            )
        }
        return (provider.workspace(base: base, currentText: text), computed)
    }
}

extension CompletionWorkspace {
    /// `==` compares strings by canonical equivalence; a rename between NFC and NFD
    /// spellings must still republish the path the completion inserts.
    func isLiterallyIdentical(to other: CompletionWorkspace) -> Bool {
        func same(_ lhs: [String], _ rhs: [String]) -> Bool {
            lhs.elementsEqual(rhs) { ExactSourceText.matches($0, $1) }
        }
        let pathMatches = switch (currentFilePath, other.currentFilePath) {
        case (nil, nil): true
        case let (lhs?, rhs?): ExactSourceText.matches(lhs, rhs)
        default: false
        }
        return pathMatches && same(markdownFilePaths, other.markdownFilePaths)
            && same(imageFilePaths, other.imageFilePaths)
            && same(currentFileHeadingAnchors, other.currentFileHeadingAnchors)
            && same(frontmatterKeys, other.frontmatterKeys)
            && same(componentNames, other.componentNames)
            && same(recentlyUsedCompletionIDs, other.recentlyUsedCompletionIDs)
    }
}

private struct WorkspaceSearchDirtyOverlayInput: Sendable {
    let fileURL: URL
    let fileKind: FileKind
    let text: String
}

@MainActor
extension AppState {
    /// Refreshes completion metadata. Paths and sibling frontmatter keys are read once per
    /// installed capture and current file; a typing pause recomputes only heading anchors and
    /// MDX component names, and republishes only when the result literally changed.
    func scheduleCompletionWorkspaceRefresh(
        debounceNanoseconds: UInt64 = 0, workspaceGeneration expectedGeneration: UInt64? = nil
    ) {
        windowState.completionWorkspaceTask?.cancel()
        let snapshot = workspaceRootContext.workspaceSnapshot
        let rootAuthority = workspaceRootContext.workspaceSearchRootAuthority
        let captureGeneration = workspaceRootContext.workspaceInstalledCaptureGeneration
        let generation = expectedGeneration ?? workspaceRootContext.workspaceGeneration
        let fileURL = shownSession.fileURL
        let text = shownSession.text
        let currentLocation = completionCurrentFileLocation(rootAuthority: rootAuthority)
        let baseLookup: CompletionWorkspaceBaseLookup =
            if let cache = windowState.completionWorkspaceBaseCache, let captureGeneration, let currentLocation,
            cache.captureGeneration == captureGeneration, cache.currentFileLocation == currentLocation
            { .cached(cache.base) } else { .uncached }

        windowState.completionWorkspaceTask = Task { @MainActor [weak self] in
            if debounceNanoseconds > 0 {
                do { try await Task.sleep(nanoseconds: debounceNanoseconds) } catch { return }
            }
            let (workspace, computedBase) = await Task.detached(priority: .utility) {
                CompletionWorkspaceRefresh.workspace(
                    currentFileLocation: currentLocation, snapshot: snapshot,
                    fileURL: fileURL, text: text, baseLookup: baseLookup
                )
            }.value
            guard let self, !Task.isCancelled, workspaceRootContext.workspaceGeneration == generation,
                  rootAuthority == nil ||
                  (workspaceRootContext.workspaceInstalledCaptureGeneration == generation
                      && workspaceRootContext.workspaceSearchRootAuthority == rootAuthority)
            else { return }
            if case let .computed(base) = computedBase, let captureGeneration, let currentLocation,
               workspaceRootContext.workspaceInstalledCaptureGeneration == captureGeneration
            {
                windowState.completionWorkspaceBaseCache = CompletionWorkspaceBaseCache(
                    captureGeneration: captureGeneration, currentFileLocation: currentLocation, base: base
                )
            }
            guard !windowState.completionWorkspace.isLiterallyIdentical(to: workspace) else { return }
            windowState.completionWorkspace = workspace
        }
    }

    private func completionCurrentFileLocation(rootAuthority: WorkspaceFileSystemRootAuthority?)
        -> WorkspaceFileSystemLocation?
    {
        if let loc = retainedAnchoredSessionLocation(for: shownSession) {
            return loc.rootAuthority == rootAuthority ? loc : nil
        }
        guard let rootAuthority, let fileURL = shownSession.fileURL,
              let rel = try? rootAuthority.relativePath(forFileURL: fileURL)
        else { return nil }
        return try? rootAuthority.location(relativePath: rel)
    }

    func workspaceSearchDirtyOverlays(rootAuthority: WorkspaceFileSystemRootAuthority) async throws
        -> WorkspaceSearchOverlayCollection
    {
        let cached = registry.warmSessionEntries.sorted {
            Self.workspaceSearchPathLessThan($0.url.absoluteString, $1.url.absoluteString)
        }
        .map(\.session)
        var seen: Set<ObjectIdentifier> = []
        var inputs: [WorkspaceSearchDirtyOverlayInput] = []
        for session in registry.sessions(from: [.windowDocuments]) + cached where session.isDirty {
            let id = ObjectIdentifier(session)
            let unanchored: WorkspaceFileSystemLocation? =
                if case let .proven(proof)? = registry.table[session: id]
                        .unanchoredOwnershipProof
                {
                    proof.installedWorkspaceLocation
                } else {
                    nil
                }
            let retained = anchoredSessionFileBinding(for: session)?.location ?? unanchored
            guard seen.insert(id).inserted, retained?.rootAuthority == rootAuthority,
                  let fileURL = retained?.fileURL, !registry.table[url: fileURL].isDetached,
                  FileKind(url: fileURL) == session.fileKind
            else { continue }
            inputs.append(WorkspaceSearchDirtyOverlayInput(
                fileURL: fileURL,
                fileKind: session.fileKind,
                text: session.text
            ))
        }
        return try await withThrowingTaskGroup(of: WorkspaceSearchOverlayCollection.self) { group in
            group.addTask(priority: .utility) { [inputs] in
                var seenPaths: [String] = []
                var overlays: [WorkspaceSearchOverlay] = []
                for input in inputs {
                    try Task.checkCancellation()
                    guard let loc = try? rootAuthority.canonicalizedLocation(forFileURL: input.fileURL),
                          FileKind(url: loc.fileURL) == input.fileKind,
                          !seenPaths.contains(where: { ExactSourceText.matches($0, loc.relativePath) })
                    else { continue }
                    seenPaths.append(loc.relativePath)
                    try overlays.append(WorkspaceSearchOverlay(relativePath: loc.relativePath, text: input.text))
                }
                return try WorkspaceSearchOverlayCollection(overlays)
            }
            defer { group.cancelAll() }
            guard let overlays = try await group.next() else { throw CancellationError() }
            return overlays
        }
    }

    func applyWorkspaceSearchEvent(
        _ event: WorkspaceSearchEvent,
        expectedContext: WorkspaceSearchContext,
        taskToken: UUID
    ) {
        applyWorkspaceSearchEvents([event], expectedContext: expectedContext, taskToken: taskToken)
    }

    func applyWorkspaceSearchEvents(
        _ events: [WorkspaceSearchEvent],
        expectedContext: WorkspaceSearchContext,
        taskToken: UUID
    ) {
        guard !events.isEmpty, windowState.workspaceSearchTaskToken == taskToken,
              windowState.workspaceSearchState.phase == .searching else { return }
        var state = windowState.workspaceSearchState
        var mutated = false
        for event in events {
            guard state.phase == .searching,
                  workspaceSearchContextsMatch(event.context, expectedContext),
                  isActiveWorkspaceSearchContext(event.context)
            else { continue }
            mutated = true
            switch event {
            case let .fileResult(_, result): Self.upsertSorted(result, path: \.relativePath, into: &state.fileResults)
            case let .skippedFile(_, skipped): Self.upsertSorted(
                    skipped,
                    path: \.relativePath,
                    into: &state.skippedFiles
                )
            case let .progress(_, progress): state.progress = progress
            case let .completed(_, summary):
                state.summary = summary
                state.skippedFiles = summary.skippedFiles.sorted { Self.workspaceSearchPathLessThan(
                    $0.relativePath,
                    $1.relativePath
                ) }
                state.phase = .completed
            case let .failed(_, failure): state.phase = .serviceFailure(failure)
            case let .validationFailure(_, error): state.phase = .validationFailure(error)
            }
        }
        if mutated { windowState.workspaceSearchState = state }
    }

    /// `fileResults` stays sorted by path, so a result is placed by binary search instead of
    /// a linear lookup plus a full re-sort per event (quadratic over a large result set).
    func applyWorkspaceSearchFileResult(_ result: WorkspaceSearchFileResult) {
        Self.upsertSorted(result, path: \.relativePath, into: &windowState.workspaceSearchState.fileResults)
    }

    func applyWorkspaceSearchSkippedFile(_ skipped: WorkspaceSearchSkippedFile) {
        Self.upsertSorted(skipped, path: \.relativePath, into: &windowState.workspaceSearchState.skippedFiles)
    }

    private static func upsertSorted<Element>(
        _ item: Element,
        path: KeyPath<Element, String>,
        into list: inout [Element]
    ) {
        let target = item[keyPath: path]
        var lo = 0
        var hi = list.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if workspaceSearchPathLessThan(list[mid][keyPath: path], target) { lo = mid + 1 } else { hi = mid }
        }
        var idx = lo
        while idx < list.count, !workspaceSearchPathLessThan(target, list[idx][keyPath: path]) {
            if ExactSourceText.matches(list[idx][keyPath: path], target) {
                list[idx] = item
                return
            }
            idx += 1
        }
        list.insert(item, at: lo)
    }

    static func workspaceSearchPathLessThan(_ first: String, _ second: String) -> Bool {
        first.utf8.lexicographicallyPrecedes(second.utf8)
    }
}

private extension WorkspaceSearchEvent {
    var context: WorkspaceSearchContext {
        switch self {
        case let .fileResult(ctx, _), let .skippedFile(ctx, _), let .progress(ctx, _),
             let .completed(ctx, _), let .failed(ctx, _), let .validationFailure(ctx, _): ctx
        }
    }
}
