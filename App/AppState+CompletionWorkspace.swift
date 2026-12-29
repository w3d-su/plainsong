import AppKit
import Combine
import EditorKit
import Foundation
import MarkdownCore
import SwiftUI
import WorkspaceKit

@MainActor protocol WorkspaceSearchStreamProviding {
    func events(for request: WorkspaceSearchRequest) -> AsyncStream<WorkspaceSearchEvent>
}

extension WorkspaceSearchService: WorkspaceSearchStreamProviding {}

struct WorkspaceSearchState: Equatable {
    enum Phase: Equatable {
        case idle, debouncing, searching, completed
        case validationFailure(WorkspaceSearchValidationError), serviceFailure(WorkspaceSearchServiceFailure)
    }

    var activeQuery: TextSearchQuery?, queryGeneration: UInt64 = 0, activeContext: WorkspaceSearchContext?
    var phase: Phase = .idle, fileResults: [WorkspaceSearchFileResult] = []
    var skippedFiles: [WorkspaceSearchSkippedFile] = [], progress: WorkspaceSearchProgress?
    var summary: WorkspaceSearchSummary?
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

struct CompletionWorkspaceBaseCache {
    let captureGeneration: UInt64, currentFileLocation: FSLocation, base: CompletionWorkspaceBase?
}

extension CompletionWorkspace {
    func isLiterallyIdentical(to other: CompletionWorkspace) -> Bool {
        let same: ([String], [String]) -> Bool = { $0.elementsEqual($1) { ExactSourceText.matches($0, $1) } }
        let pathOK = (currentFilePath == nil && other.currentFilePath == nil)
            || (currentFilePath != nil && other.currentFilePath != nil
                && ExactSourceText.matches(currentFilePath!, other.currentFilePath!))
        return pathOK && same(markdownFilePaths, other.markdownFilePaths) && same(imageFilePaths, other.imageFilePaths)
            && same(currentFileHeadingAnchors, other.currentFileHeadingAnchors)
            && same(frontmatterKeys, other.frontmatterKeys) && same(componentNames, other.componentNames)
            && same(recentlyUsedCompletionIDs, other.recentlyUsedCompletionIDs)
    }
}

enum EditorLayoutMode: String, CaseIterable, Equatable {
    case sourcePreview, sourceOnly, wysiwyg
    var usesWYSIWYGPresentation: Bool {
        self == .wysiwyg
    }

    func next(isWYSIWYGAvailable: Bool) -> EditorLayoutMode {
        self == .sourcePreview ? .sourceOnly : self == .sourceOnly ? (isWYSIWYGAvailable ? .wysiwyg : .sourcePreview)
            : .sourcePreview
    }
}

private struct DirtyOverlayInput: Sendable { let fileURL: URL, fileKind: FileKind, text: String }

@MainActor extension AppState {
    func scheduleCompletionWorkspaceRefresh(
        debounceNanoseconds: UInt64 = 0, workspaceGeneration expectedGen: UInt64? = nil
    ) {
        windowState.completionWorkspaceTask?.cancel()
        let rctx = workspaceRootContext, snap = rctx.workspaceSnapshot, rootAuth = rctx.workspaceSearchRootAuthority
        let capGen = rctx.workspaceInstalledCaptureGeneration, gen = expectedGen ?? rctx.workspaceGeneration
        let (fileURL, text) = (shownSession.fileURL, shownSession.text)
        let loc: FSLocation? = if let ret = retainedAnchoredSessionLocation(for: shownSession) {
            ret.rootAuthority == rootAuth ? ret : nil
        } else {
            rootAuth.flatMap { auth in
                fileURL.flatMap { try? auth.relativePath(forFileURL: $0) }
                    .flatMap { try? auth.location(relativePath: $0) }
            }
        }
        let cache = windowState.completionWorkspaceBaseCache
        let useCache = cache.map { capGen == $0.captureGeneration && loc == $0.currentFileLocation } ?? false
        let cached: CompletionWorkspaceBase?? = useCache ? .some(cache?.base) : nil
        windowState.completionWorkspaceTask = Task { @MainActor [weak self] in
            if debounceNanoseconds > 0 {
                do { try await Task.sleep(nanoseconds: debounceNanoseconds) } catch { return }
            }
            let (ws, computed) = await Self.computeCompletionWorkspace(
                loc: loc, snap: snap, fileURL: fileURL, text: text, cached: cached
            )
            guard let self, !Task.isCancelled, workspaceRootContext.workspaceGeneration == gen,
                  rootAuth == nil || (workspaceRootContext.workspaceInstalledCaptureGeneration == gen
                      && workspaceRootContext.workspaceSearchRootAuthority == rootAuth) else { return }
            if let base = computed, let capGen, let loc,
               workspaceRootContext.workspaceInstalledCaptureGeneration == capGen
            { windowState.completionWorkspaceBaseCache = .init(captureGeneration: capGen,
                                                               currentFileLocation: loc, base: base) }
            if !windowState.completionWorkspace.isLiterallyIdentical(to: ws) { windowState.completionWorkspace = ws }
        }
    }

    private nonisolated static func computeCompletionWorkspace(
        loc: FSLocation?, snap: WorkspaceFileSnapshot?, fileURL: URL?, text: String, cached: CompletionWorkspaceBase??
    ) async -> (CompletionWorkspace, CompletionWorkspaceBase??) {
        await Task.detached(priority: .utility) {
            let prov = CompletionWorkspaceProvider()
            guard let loc, let snap else {
                let fb = CompletionWorkspace(currentFilePath: fileURL?.lastPathComponent, currentFileHeadingAnchors: [])
                let res = try? prov.workspace(rootURL: nil, currentFileURL: fileURL, currentText: text, tree: nil)
                return (res ?? fb, nil)
            }
            let base: CompletionWorkspaceBase? = if let hit = cached { hit } else {
                try? prov.workspaceBase(rootAuthority: loc.rootAuthority, currentFileLocation: loc, snapshot: snap)
            }
            let comp: CompletionWorkspaceBase?? = cached != nil ? nil : .some(base)
            guard let base else {
                let fb = CompletionWorkspace(currentFilePath: loc.fileURL.lastPathComponent,
                                             currentFileHeadingAnchors: [])
                return (fb, comp)
            }
            return (prov.workspace(base: base, currentText: text), comp)
        }.value
    }

    func workspaceSearchDirtyOverlays(rootAuthority: FSRootAuthority) async throws -> WorkspaceSearchOverlayCollection {
        let cached = registry.warmSessionEntries
            .sorted { Self.pathLT($0.url.absoluteString, $1.url.absoluteString) }.map(\.session)
        var seen: Set<ObjectIdentifier> = [], inputs: [DirtyOverlayInput] = []
        for ses in registry.sessions(from: [.windowDocuments]) + cached where ses.isDirty {
            var unanchored: FSLocation?
            if case let .proven(pr)? = registry[ses]
                .unanchoredOwnershipProof { unanchored = pr.installedWorkspaceLocation }
            let ret = anchoredSessionFileBinding(for: ses)?.location ?? unanchored
            guard seen.insert(ObjectIdentifier(ses)).inserted, ret?.rootAuthority == rootAuthority,
                  let fileURL = ret?.fileURL, !registry[fileURL].isDetached, FileKind(url: fileURL) == ses.fileKind
            else { continue }
            inputs.append(.init(fileURL: fileURL, fileKind: ses.fileKind, text: ses.text))
        }
        return try await withThrowingTaskGroup(of: WorkspaceSearchOverlayCollection.self) { group in
            group.addTask(priority: .utility) { [inputs] in
                var seenPaths: [String] = [], overlays: [WorkspaceSearchOverlay] = []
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
            guard let overlays = try await group.next() else { throw CancellationError() }; return overlays
        }
    }

    func applyWorkspaceSearchEvent(
        _ event: WorkspaceSearchEvent, expectedContext: WorkspaceSearchContext, taskToken: UUID
    ) {
        applyWorkspaceSearchEvents([event], expectedContext: expectedContext, taskToken: taskToken)
    }

    func applyWorkspaceSearchEvents(
        _ events: [WorkspaceSearchEvent], expectedContext: WorkspaceSearchContext, taskToken: UUID
    ) {
        guard !events.isEmpty, windowState.workspaceSearchTaskToken == taskToken,
              windowState.workspaceSearchState.phase == .searching else { return }
        var state = windowState.workspaceSearchState, mutated = false
        for event in events {
            let ctx = event.searchContext
            guard state.phase == .searching, workspaceSearchContextsMatch(ctx, expectedContext),
                  isActiveWorkspaceSearchContext(ctx) else { continue }
            mutated = true
            switch event {
            case let .fileResult(_, res): Self.upsertSorted(res, path: \.relativePath, into: &state.fileResults)
            case let .skippedFile(_, skip): Self.upsertSorted(skip, path: \.relativePath, into: &state.skippedFiles)
            case let .progress(_, prog): state.progress = prog
            case let .completed(_, sum):
                state.summary = sum; state.phase = .completed
                state.skippedFiles = sum.skippedFiles.sorted { Self.pathLT($0.relativePath, $1.relativePath) }
            case let .failed(_, failure): state.phase = .serviceFailure(failure)
            case let .validationFailure(_, error): state.phase = .validationFailure(error)
            }
        }
        if mutated { windowState.workspaceSearchState = state }
    }

    func applyWorkspaceSearchFileResult(_ result: WorkspaceSearchFileResult) {
        Self.upsertSorted(result, path: \.relativePath, into: &windowState.workspaceSearchState.fileResults)
    }

    func applyWorkspaceSearchSkippedFile(_ skipped: WorkspaceSearchSkippedFile) {
        Self.upsertSorted(skipped, path: \.relativePath, into: &windowState.workspaceSearchState.skippedFiles)
    }

    private static func upsertSorted<T>(_ item: T, path: KeyPath<T, String>, into list: inout [T]) {
        let target = item[keyPath: path]; var lo = 0, hi = list.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if pathLT(list[mid][keyPath: path], target) { lo = mid + 1 } else { hi = mid }
        }
        var idx = lo
        while idx < list.count, !pathLT(target, list[idx][keyPath: path]) {
            if ExactSourceText.matches(list[idx][keyPath: path], target) { list[idx] = item; return }; idx += 1
        }
        list.insert(item, at: lo)
    }

    private static let pathLT: @Sendable (String, String) -> Bool = { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    var isPreviewVisible: Bool {
        layoutMode == .sourcePreview
    }

    func requestEditorFocus() {
        storeEditorFocusRequestID(editorFocusRequestID + 1)
    }

    var isExperimentalWYSIWYGAvailable: Bool {
        preferences.experimentalWYSIWYGEnabled && isWYSIWYGMechanismHealthy
    }

    var shouldUseWYSIWYGPresentation: Bool {
        layoutMode == .wysiwyg && isExperimentalWYSIWYGAvailable
    }

    var layoutModeCommandTitle: String {
        layoutMode == .sourcePreview ? "Show Source Only" : layoutMode == .wysiwyg ? "Show Source + Preview"
            : (isExperimentalWYSIWYGAvailable ? "Show WYSIWYG (Experimental)" : "Show Preview")
    }

    func cycleLayoutMode() {
        setLayoutMode(layoutMode.next(isWYSIWYGAvailable: isExperimentalWYSIWYGAvailable))
    }

    func togglePreview() {
        cycleLayoutMode()
    }

    func dismissWYSIWYGFallbackMessage() {
        if wysiwygFallbackMessage != nil { storeWYSIWYGFallbackMessage(nil) }
    }

    func setLayoutMode(_ requested: EditorLayoutMode) {
        if requested == .wysiwyg, !isExperimentalWYSIWYGAvailable { fallbackWYSIWYGIfUnavailable() } else {
            dismissWYSIWYGFallbackMessage(); applyLayoutMode(requested)
        }
    }

    func handleWYSIWYGMechanismFailure(_ reason: String) {
        guard isWYSIWYGMechanismHealthy || layoutMode == .wysiwyg else { return }
        storeWYSIWYGMechanismHealthy(false); applyLayoutMode(.sourceOnly, fallbackReason: reason)
    }

    func observeCurrentDocument() {
        windowState.documentChangeCancellable?.cancel()
        windowState.documentChangeCancellable = Publishers.Merge3(
            shownSession.$fileURL.dropFirst().map { _ in () }, shownSession.$fileKind.dropFirst().map { _ in () },
            shownSession.$isDirty.dropFirst().map { _ in () }
        ).sink { [weak self] _ in self?.objectWillChange.send() }
    }

    var currentDocumentRelativePathInWorkspace: String? {
        guard let rootURL = workspaceRootURL else { return nil }; let rctx = workspaceRootContext
        if let loc = retainedManagedSessionLocation(for: shownSession),
           rctx.workspaceSearchRootAuthority.map({ loc.rootAuthority == $0 }) == true
           || loc.rootAuthority.originalRootURL.matchesPath(rootURL) { return loc.relativePath }
        guard let fileURL = shownSession.fileURL else { return nil }
        let filePath = fileURL.standardizedFileURL.path(percentEncoded: false)
        let canon = (rctx.workspaceSearchRootAuthority ?? rctx.registrationAuthority)?
            .canonicalRootURL.standardizedFileURL.path(percentEncoded: false)
        for rootPath in [rootURL.standardizedFileURL.path(percentEncoded: false)] + (canon.map { [$0] } ?? []) {
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            if filePath.hasPrefix(prefix) { return String(filePath.dropFirst(prefix.count)) }
        }
        return nil
    }

    func handlePreferencesChanged() {
        if layoutMode == .wysiwyg, !isExperimentalWYSIWYGAvailable { fallbackWYSIWYGIfUnavailable() }
        objectWillChange.send(); scheduleAutosave()
    }

    private func fallbackWYSIWYGIfUnavailable() {
        let reason = preferences.experimentalWYSIWYGEnabled
            ? "WYSIWYG editor mechanism is unhealthy" : "Experimental WYSIWYG is disabled"
        applyLayoutMode(.sourceOnly, fallbackReason: reason)
    }

    private func applyLayoutMode(_ mode: EditorLayoutMode, fallbackReason: String? = nil) {
        if let reason = fallbackReason {
            let msg = "\(reason); falling back to source-only layout without changing source text."
            storeWYSIWYGFallbackMessage(msg); NSLog("[Plainsong] %@", msg)
        }
        if layoutMode != mode { storeLayoutMode(mode) }
        registry.userDefaults.set(mode.rawValue, forKey: Self.layoutModeDefaultsKey)
    }
}

private extension WorkspaceSearchEvent {
    var searchContext: WorkspaceSearchContext {
        switch self {
        case let .fileResult(ctx, _), let .skippedFile(ctx, _), let .progress(ctx, _),
             let .completed(ctx, _), let .failed(ctx, _), let .validationFailure(ctx, _): ctx
        }
    }
}
