import Foundation
import MarkdownCore

struct WorkspaceSearchCandidatePlan: Sendable {
    let items: [WorkspaceSearchCandidatePlanItem]
    let candidateFileCount: Int
    let ignoredFileCount: Int
}

enum WorkspaceSearchCandidatePlanItem: Sendable {
    case ignored(sortKey: String)
    case skipped(sortKey: String, skippedFile: WorkspaceSearchSkippedFile)
    case candidate(sortKey: String, candidate: WorkspaceSearchCandidate)

    var sortKey: String {
        switch self {
        case let .ignored(sortKey), let .skipped(sortKey, _), let .candidate(sortKey, _): sortKey
        }
    }
}

struct WorkspaceSearchCandidate: Sendable {
    let relativePath: String
    let overlay: WorkspaceSearchOverlay?
}

enum WorkspaceSearchCandidatePlanner {
    enum EntryClassification {
        case invalid(WorkspaceSearchCandidatePlanItem)
        case hardIgnored(String)
        case candidate(String)
    }

    static func makePlan(
        request: WorkspaceSearchRequest,
        reader: any WorkspaceSearchFileReading
    ) async throws -> WorkspaceSearchCandidatePlan {
        let basePlan = try await makeBasePlan(
            snapshot: request.snapshot,
            rootAuthority: request.rootAuthority,
            limits: request.limits,
            reader: reader
        )
        return bindOverlays(request.dirtyOverlays, to: basePlan)
    }

    /// Produces an overlay-independent plan so it can be cached per `(rootAuthority, workspaceGeneration)`.
    static func makeBasePlan(
        snapshot: WorkspaceFileSnapshot,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        limits: WorkspaceSearchLimits,
        reader: any WorkspaceSearchFileReading
    ) async throws -> WorkspaceSearchCandidatePlan {
        let entries = snapshot.entries
            .filter(\.kind.isEditableMarkdown)
            .sorted(by: compare)

        let rootValid = try validateRootBinding(rootAuthority)
        let classifications = try await classifyEntries(
            entries, rootAuthority: rootAuthority, rootValid: rootValid, limits: limits
        )
        let partitioned = partitionClassifications(classifications)

        let ignorePolicy = try await WorkspaceSearchIgnorePolicy.load(
            rootAuthority: rootAuthority,
            candidatePaths: partitioned.validPaths,
            limits: limits,
            reader: reader
        )
        try Task.checkCancellation()
        return assemblePlan(partitioned: partitioned, ignorePolicy: ignorePolicy)
    }

    static func bindOverlays(
        _ overlays: WorkspaceSearchOverlayCollection,
        to basePlan: WorkspaceSearchCandidatePlan
    ) -> WorkspaceSearchCandidatePlan {
        guard !overlays.overlays.isEmpty else { return basePlan }
        let items = basePlan.items.map { item -> WorkspaceSearchCandidatePlanItem in
            guard case let .candidate(sortKey, candidate) = item else { return item }
            return .candidate(
                sortKey: sortKey,
                candidate: WorkspaceSearchCandidate(
                    relativePath: candidate.relativePath,
                    overlay: overlays[candidate.relativePath]
                )
            )
        }
        return WorkspaceSearchCandidatePlan(
            items: items,
            candidateFileCount: basePlan.candidateFileCount,
            ignoredFileCount: basePlan.ignoredFileCount
        )
    }

    static func hasMarkdownExtension(_ path: String) -> Bool {
        let utf8 = path.utf8
        guard let dot = utf8.lastIndex(of: 0x2E) else { return false }
        if let slash = utf8.lastIndex(of: 0x2F), dot <= slash { return false }
        let afterDot = utf8.index(after: dot)
        guard afterDot < utf8.endIndex else { return false }
        return FileKind(fileExtension: String(path[afterDot...])) != nil
    }
}

private extension WorkspaceSearchCandidatePlanner {
    struct PartitionedEntries {
        var invalidItems: [WorkspaceSearchCandidatePlanItem] = []
        var hardIgnoredItems: [WorkspaceSearchCandidatePlanItem] = []
        var validPaths: [String] = []
    }

    /// Validates that the retained root directory still owns its canonical path once per plan
    /// (prevents reading from a moved/replaced workspace root on the fast `openat` path).
    static func validateRootBinding(_ rootAuthority: WorkspaceFileSystemRootAuthority) throws -> Bool {
        do {
            try rootAuthority.validateCanonicalBinding()
            return true
        } catch WorkspaceAnchoredFileSystemError.cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return false
        }
    }

    static func partitionClassifications(_ classifications: [EntryClassification]) -> PartitionedEntries {
        var result = PartitionedEntries()
        var seenCandidateKeys: Set<WorkspacePathByteKey> = []
        var seenIgnoredKeys: Set<WorkspacePathByteKey> = []

        for classification in classifications {
            switch classification {
            case let .invalid(item):
                result.invalidItems.append(item)
            case let .hardIgnored(path):
                // Deduplicate symlink aliases resolving to the same ignored file.
                if seenIgnoredKeys.insert(WorkspacePathByteKey(path)).inserted {
                    result.hardIgnoredItems.append(.ignored(sortKey: path))
                }
            case let .candidate(path):
                if seenCandidateKeys.insert(WorkspacePathByteKey(path)).inserted {
                    result.validPaths.append(path)
                }
            }
        }
        return result
    }

    static func assemblePlan(
        partitioned: PartitionedEntries,
        ignorePolicy: WorkspaceSearchIgnorePolicy
    ) -> WorkspaceSearchCandidatePlan {
        var items = partitioned.invalidItems
        items.reserveCapacity(
            partitioned.invalidItems.count + partitioned.hardIgnoredItems.count + partitioned.validPaths.count
        )
        items.append(contentsOf: partitioned.hardIgnoredItems)
        var ignoredCount = partitioned.hardIgnoredItems.count
        for path in partitioned.validPaths {
            if ignorePolicy.isIgnored(relativePath: path) {
                items.append(.ignored(sortKey: path))
                ignoredCount += 1
            } else {
                items.append(.candidate(
                    sortKey: path,
                    candidate: WorkspaceSearchCandidate(relativePath: path, overlay: nil)
                ))
            }
        }
        items.sort(by: comparePlanItems)
        return WorkspaceSearchCandidatePlan(
            items: items,
            candidateFileCount: items.count,
            ignoredFileCount: ignoredCount
        )
    }

    static func compare(_ first: WorkspaceFileSnapshot.Entry, _ second: WorkspaceFileSnapshot.Entry) -> Bool {
        let firstKey = WorkspacePathByteKey(first.relativePath)
        let secondKey = WorkspacePathByteKey(second.relativePath)
        if firstKey != secondKey { return firstKey < secondKey }
        return (first.identity ?? "") < (second.identity ?? "")
    }

    static func planItemRank(_ item: WorkspaceSearchCandidatePlanItem) -> Int {
        switch item {
        case .candidate: 0
        case .skipped: 1
        case .ignored: 2
        }
    }

    static func comparePlanItems(
        _ first: WorkspaceSearchCandidatePlanItem,
        _ second: WorkspaceSearchCandidatePlanItem
    ) -> Bool {
        let firstKey = WorkspacePathByteKey(first.sortKey)
        let secondKey = WorkspacePathByteKey(second.sortKey)
        return firstKey == secondKey ? planItemRank(first) < planItemRank(second) : firstKey < secondKey
    }
}
