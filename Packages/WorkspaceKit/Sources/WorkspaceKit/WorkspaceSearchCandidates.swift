import Foundation
import MarkdownCore
import WorkspaceCore

struct WorkspaceSearchCandidatePlan {
    let items: [WorkspaceSearchCandidatePlanItem]
    let candidateFileCount: Int
    let ignoredFileCount: Int
}

enum WorkspaceSearchCandidatePlanItem {
    case ignored(sortKey: String)
    case skipped(sortKey: String, skippedFile: WorkspaceSearchSkippedFile)
    case candidate(sortKey: String, candidate: WorkspaceSearchCandidate)

    var sortKey: String {
        switch self {
        case let .ignored(sortKey), let .skipped(sortKey, _), let .candidate(sortKey, _):
            sortKey
        }
    }
}

struct WorkspaceSearchCandidate {
    let relativePath: String

    /// Share the immutable index so each candidate stays small even with retained file authorities.
    fileprivate let overlays: [WorkspacePathByteKey: WorkspaceSearchOverlay]

    var overlay: WorkspaceSearchOverlay? {
        overlays.isEmpty ? nil : overlays[WorkspacePathByteKey(relativePath)]
    }
}

enum WorkspaceSearchCandidatePlanner {
    static func makePlan(
        request: WorkspaceSearchRequest,
        reader: any WorkspaceSearchFileReading
    ) async throws -> WorkspaceSearchCandidatePlan {
        let entries = request.snapshot.entries
            .filter(\.kind.isEditableMarkdown)
            .sorted(by: compare)
        var invalidItems: [WorkspaceSearchCandidatePlanItem] = []
        var validPaths: [String] = []
        var hardIgnoredItems: [WorkspaceSearchCandidatePlanItem] = []
        var seenCandidatePathKeys: Set<WorkspacePathByteKey> = []

        let root = request.rootAuthority.searchPlanningRoot()
        let classifications = try await classifyEntries(entries, root: root, limits: request.limits)
        let overlays = try plannedOverlays(request.dirtyOverlays, for: classifications, root: root)
        for classification in classifications {
            switch classification {
            case let .invalid(item):
                invalidItems.append(item)
            case let .hardIgnored(item):
                hardIgnoredItems.append(item)
            case let .candidate(_, path):
                if seenCandidatePathKeys.insert(WorkspacePathByteKey(path)).inserted {
                    validPaths.append(path)
                }
            }
        }

        let ignorePolicy = try await WorkspaceSearchIgnorePolicy.load(
            rootAuthority: request.rootAuthority,
            candidatePaths: validPaths,
            limits: request.limits,
            reader: reader
        )
        try Task.checkCancellation()

        var items = invalidItems
        items.append(contentsOf: hardIgnoredItems)
        for path in validPaths {
            if ignorePolicy.isIgnored(relativePath: path) {
                items.append(.ignored(sortKey: path))
            } else {
                let candidate = WorkspaceSearchCandidate(relativePath: path, overlays: overlays)
                items.append(.candidate(sortKey: path, candidate: candidate))
            }
        }
        items.sort(by: comparePlanItems)

        return WorkspaceSearchCandidatePlan(
            items: items,
            candidateFileCount: items.count,
            ignoredFileCount: items.reduce(into: 0) { count, item in
                if case .ignored = item {
                    count += 1
                }
            }
        )
    }

    /// Bind dirty sessions before deduplication because an alias can sort before its target.
    /// Plain path-only overlays retain their byte-exact keys.
    private static func plannedOverlays(
        _ collection: WorkspaceSearchOverlayCollection,
        for entries: [WorkspaceSearchCandidateClassification],
        root: WorkspaceFileSystemRootAuthority
    ) throws -> [WorkspacePathByteKey: WorkspaceSearchOverlay] {
        var overlays = collection.storage
        guard !overlays.isEmpty else { return overlays }
        var pending = overlays.filter { $0.value.retainedFile != nil }
        for case let .candidate(source, path) in entries {
            if pending.isEmpty { break }
            try Task.checkCancellation()
            guard let overlay = pending.removeValue(forKey: WorkspacePathByteKey(source)) else { continue }
            let key = WorkspacePathByteKey(path)
            if overlays[key] == nil { overlays[key] = overlay }
        }

        // A snapshot can list only an alias. Resolve its session with the same lookup and
        // keep the original key reserved even on failure, so a dirty path never falls back to disk.
        for key in pending.keys.sorted() {
            try Task.checkCancellation()
            guard let overlay = pending[key],
                  let current = try? root.searchLocation(relativePath: overlay.relativePath)
            else { continue }
            let resolved = WorkspacePathByteKey(current.relativePath)
            if overlays[resolved] == nil { overlays[resolved] = overlay }
        }
        return overlays
    }

    private static func classifyEntries(
        _ entries: [WorkspaceFileSnapshot.Entry],
        root: WorkspaceFileSystemRootAuthority,
        limits: WorkspaceSearchLimits
    ) async throws -> [WorkspaceSearchCandidateClassification] {
        let workers = min(4, limits.maximumConcurrentReads)
        guard entries.count >= 64, workers > 1 else {
            return try entries.map { try classify($0, root: root) }
        }
        let batchSize = (entries.count + workers - 1) / workers
        return try await withThrowingTaskGroup(of: (Int, [WorkspaceSearchCandidateClassification]).self) { group in
            for start in stride(from: 0, to: entries.count, by: batchSize) {
                let slice = entries[start ..< min(start + batchSize, entries.count)]
                group.addTask {
                    try (start / batchSize, slice.map { try classify($0, root: root) })
                }
            }
            var batches = Array(repeating: [WorkspaceSearchCandidateClassification](), count: workers)
            for try await (index, batch) in group {
                batches[index] = batch
            }
            return batches.flatMap { $0 }
        }
    }

    private static func classify(
        _ entry: WorkspaceFileSnapshot.Entry,
        root: WorkspaceFileSystemRootAuthority
    ) throws -> WorkspaceSearchCandidateClassification {
        try Task.checkCancellation()
        let sortKey = entry.relativePath
        let relativePath: String
        do {
            relativePath = try WorkspaceRootContainment.normalizedRelativePath(entry.relativePath)
        } catch {
            return .invalid(.skipped(
                sortKey: sortKey,
                skippedFile: WorkspaceSearchSkippedFile(
                    relativePath: entry.relativePath,
                    reason: skipReason(for: error)
                )
            ))
        }

        let canonicalLocation: WorkspaceFileSystemLocation
        do {
            canonicalLocation = try root.searchLocation(relativePath: relativePath)
        } catch WorkspaceAnchoredFileSystemError.missing {
            // A stale snapshot entry remains a candidate so the production anchored read
            // owns the typed `disappeared` decision. A dangling alias is still rejected by
            // that no-follow read rather than being followed through another namespace.
            canonicalLocation = try root.location(relativePath: relativePath)
        } catch WorkspaceAnchoredFileSystemError.cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .invalid(.skipped(
                sortKey: relativePath,
                skippedFile: WorkspaceSearchSkippedFile(
                    relativePath: relativePath,
                    reason: skipReason(for: error)
                )
            ))
        }

        let canonicalRelativePath = canonicalLocation.relativePath
        guard FileKind(url: canonicalLocation.fileURL) != nil else {
            return .invalid(.skipped(
                sortKey: relativePath,
                skippedFile: WorkspaceSearchSkippedFile(
                    relativePath: relativePath,
                    reason: .unsupportedPhysicalFileKind
                )
            ))
        }

        if isAlwaysIgnored(canonicalRelativePath) {
            return .hardIgnored(.ignored(sortKey: canonicalRelativePath))
        }
        return .candidate(source: relativePath, path: canonicalRelativePath)
    }

    private static func compare(
        _ first: WorkspaceFileSnapshot.Entry,
        _ second: WorkspaceFileSnapshot.Entry
    ) -> Bool {
        let firstPathKey = WorkspacePathByteKey(first.relativePath)
        let secondPathKey = WorkspacePathByteKey(second.relativePath)
        if firstPathKey != secondPathKey {
            return firstPathKey < secondPathKey
        }
        return (first.identity ?? "") < (second.identity ?? "")
    }

    private static func planItemRank(_ item: WorkspaceSearchCandidatePlanItem) -> Int {
        switch item {
        case .candidate:
            0
        case .skipped:
            1
        case .ignored:
            2
        }
    }

    private static func comparePlanItems(
        _ first: WorkspaceSearchCandidatePlanItem,
        _ second: WorkspaceSearchCandidatePlanItem
    ) -> Bool {
        let firstPathKey = WorkspacePathByteKey(first.sortKey)
        let secondPathKey = WorkspacePathByteKey(second.sortKey)
        return firstPathKey == secondPathKey
            ? planItemRank(first) < planItemRank(second)
            : firstPathKey < secondPathKey
    }

    private static func skipReason(for error: Error) -> WorkspaceSearchSkipReason {
        switch error {
        case WorkspaceRootContainmentError.emptyRelativePath:
            .emptyPath
        case WorkspaceRootContainmentError.absolutePath:
            .absolutePath
        case WorkspaceRootContainmentError.traversal:
            .pathTraversal
        case WorkspaceRootContainmentError.symlinkEscape:
            .symlinkEscape
        case WorkspaceRootContainmentError.fileOutsideRoot:
            .symlinkEscape
        case WorkspaceAnchoredFileSystemError.symbolicLink,
             WorkspaceAnchoredFileSystemError.changedIdentity,
             WorkspaceAnchoredFileSystemError.namespaceChanged:
            .symlinkEscape
        case WorkspaceAnchoredFileSystemError.notRegularFile:
            .unsupportedPhysicalFileKind
        case WorkspaceAnchoredFileSystemError.unreadable:
            // A permission or I/O failure (a `chmod 000` ancestor) is not a containment error.
            .unreadable
        default:
            .pathTraversal
        }
    }

    private static func isAlwaysIgnored(_ relativePath: String) -> Bool {
        let components = relativePath.splitOnPathSeparator(omittingEmptySubsequences: true).map(String.init)
        return components.contains { component in
            let lowercased = component.lowercased()
            return component.hasPrefix(".")
                || WorkspaceIgnoredDirectories.names.contains(lowercased)
                || packageExtensions.contains((component as NSString).pathExtension.lowercased())
        }
    }

    private static let packageExtensions: Set<String> = [
        "app",
        "bundle",
        "framework",
        "kext",
        "mdimporter",
        "pkg",
        "plugin",
        "playground",
        "xcodeproj",
        "xcworkspace",
    ]
}

private enum WorkspaceSearchCandidateClassification {
    case invalid(WorkspaceSearchCandidatePlanItem)
    case hardIgnored(WorkspaceSearchCandidatePlanItem)
    case candidate(source: String, path: String)
}

private extension WorkspaceFileSystemRootAuthority {
    func searchLocation(relativePath: String) throws -> WorkspaceFileSystemLocation {
        if isCanonicalRegularFile(relativePath: relativePath) {
            return try location(relativePath: relativePath)
        }
        return try canonicalizedLocation(relativePath: relativePath, forSearch: true)
    }
}
