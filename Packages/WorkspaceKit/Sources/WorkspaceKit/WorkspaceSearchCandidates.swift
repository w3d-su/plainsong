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
    let overlay: WorkspaceSearchOverlay?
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
        var validEntries: [WorkspaceSearchCandidate] = []
        var hardIgnoredItems: [WorkspaceSearchCandidatePlanItem] = []
        var seenCandidatePathKeys: Set<WorkspacePathByteKey> = []

        for classification in try await classifyEntries(entries, request: request) {
            switch classification {
            case let .invalid(item):
                invalidItems.append(item)
            case let .hardIgnored(item):
                hardIgnoredItems.append(item)
            case let .candidate(candidate):
                if seenCandidatePathKeys.insert(WorkspacePathByteKey(candidate.relativePath)).inserted {
                    validEntries.append(candidate)
                }
            }
        }

        let ignorePolicy = try await WorkspaceSearchIgnorePolicy.load(
            rootAuthority: request.rootAuthority,
            candidatePaths: validEntries.map(\.relativePath),
            limits: request.limits,
            reader: reader
        )
        try Task.checkCancellation()

        var items = invalidItems
        items.append(contentsOf: hardIgnoredItems)
        for candidate in validEntries {
            if ignorePolicy.isIgnored(relativePath: candidate.relativePath) {
                items.append(.ignored(sortKey: candidate.relativePath))
            } else {
                items.append(.candidate(sortKey: candidate.relativePath, candidate: candidate))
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

    private static func classifyEntries(
        _ entries: [WorkspaceFileSnapshot.Entry], request: WorkspaceSearchRequest
    ) async throws -> [WorkspaceSearchCandidateClassification] {
        let workers = min(4, request.limits.maximumConcurrentReads)
        guard entries.count >= 64, workers > 1 else {
            return try entries.map { try classify($0, request: request) }
        }
        let batchSize = (entries.count + workers - 1) / workers
        return try await withThrowingTaskGroup(of: (Int, [WorkspaceSearchCandidateClassification]).self) { group in
            for start in stride(from: 0, to: entries.count, by: batchSize) {
                let slice = entries[start ..< min(start + batchSize, entries.count)]
                group.addTask {
                    try (start / batchSize, slice.map { try classify($0, request: request) })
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
        request: WorkspaceSearchRequest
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
            let root = request.rootAuthority
            canonicalLocation = root.isCanonicalRegularFile(relativePath: relativePath)
                ? try root.location(relativePath: relativePath)
                : try root.canonicalizedLocation(relativePath: relativePath)
        } catch WorkspaceAnchoredFileSystemError.missing {
            // A stale snapshot entry remains a candidate so the production anchored read
            // owns the typed `disappeared` decision. A dangling alias is still rejected by
            // that no-follow read rather than being followed through another namespace.
            canonicalLocation = try request.rootAuthority.location(relativePath: relativePath)
        } catch WorkspaceAnchoredFileSystemError.namespaceChanged {
            guard request.rootAuthority.hasCaseInsensitiveCanonicalRename() else {
                return .invalid(.skipped(
                    sortKey: relativePath,
                    skippedFile: WorkspaceSearchSkippedFile(
                        relativePath: relativePath,
                        reason: .symlinkEscape
                    )
                ))
            }
            // Canonicalization is an alias-resolution optimization. A case-only rename of the
            // retained root changes its descriptor-derived spelling while preserving its inode,
            // so canonicalization cannot prove its lexical binding even though a whole-path read
            // can still safely use the retained root descriptor. Keep the snapshot spelling and
            // let that read perform the no-follow, identity, and root-binding proofs.
            canonicalLocation = try request.rootAuthority.location(relativePath: relativePath)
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
        return .candidate(WorkspaceSearchCandidate(
            relativePath: canonicalRelativePath,
            overlay: request.dirtyOverlays[canonicalRelativePath]
        ))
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
    case candidate(WorkspaceSearchCandidate)
}
