import Darwin
import Foundation
import MarkdownCore
import WorkspaceCore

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

        var invalidItems: [WorkspaceSearchCandidatePlanItem] = []
        var validPaths: [String] = []
        var hardIgnoredItems: [WorkspaceSearchCandidatePlanItem] = []
        var seenCandidateKeys: Set<WorkspacePathByteKey> = []
        var seenIgnoredKeys: Set<WorkspacePathByteKey> = []

        // Validate that the retained root directory still owns its canonical path once per plan
        // (prevents reading from a moved/replaced workspace root on the fast openat path).
        let rootValid: Bool
        do {
            try rootAuthority.validateCanonicalBinding()
            rootValid = true
        } catch WorkspaceAnchoredFileSystemError.cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            rootValid = false
        }

        for classification in try await classifyEntries(
            entries,
            rootAuthority: rootAuthority,
            rootValid: rootValid,
            limits: limits
        ) {
            switch classification {
            case let .invalid(item):
                invalidItems.append(item)
            case let .hardIgnored(path):
                // Deduplicate symlink aliases resolving to the same ignored file.
                if seenIgnoredKeys.insert(WorkspacePathByteKey(path)).inserted {
                    hardIgnoredItems.append(.ignored(sortKey: path))
                }
            case let .candidate(path):
                if seenCandidateKeys.insert(WorkspacePathByteKey(path)).inserted {
                    validPaths.append(path)
                }
            }
        }

        let ignorePolicy = try await WorkspaceSearchIgnorePolicy.load(
            rootAuthority: rootAuthority,
            candidatePaths: validPaths,
            limits: limits,
            reader: reader
        )
        try Task.checkCancellation()

        var items = invalidItems
        items.reserveCapacity(invalidItems.count + hardIgnoredItems.count + validPaths.count)
        items.append(contentsOf: hardIgnoredItems)
        var ignoredCount = hardIgnoredItems.count
        for path in validPaths {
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

    private static func classifyEntries(
        _ entries: [WorkspaceFileSnapshot.Entry],
        rootAuthority: WorkspaceFileSystemRootAuthority,
        rootValid: Bool,
        limits: WorkspaceSearchLimits
    ) async throws -> [EntryClassification] {
        let workers = min(4, limits.maximumConcurrentReads)
        guard entries.count >= 64, workers > 1 else {
            return try entries.map { try classify($0, rootAuthority: rootAuthority, rootValid: rootValid) }
        }
        let batchSize = (entries.count + workers - 1) / workers
        return try await withThrowingTaskGroup(of: (Int, [EntryClassification]).self) { group in
            for start in stride(from: 0, to: entries.count, by: batchSize) {
                let slice = entries[start ..< min(start + batchSize, entries.count)]
                group.addTask {
                    try (
                        start / batchSize,
                        slice.map { try classify($0, rootAuthority: rootAuthority, rootValid: rootValid) }
                    )
                }
            }
            var batches = Array(repeating: [EntryClassification](), count: workers)
            for try await (index, batch) in group {
                batches[index] = batch
            }
            return batches.flatMap { $0 }
        }
    }

    private static func classify(
        _ entry: WorkspaceFileSnapshot.Entry,
        rootAuthority: WorkspaceFileSystemRootAuthority,
        rootValid: Bool
    ) throws -> EntryClassification {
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

        // Check lexical hard-ignores BEFORE touching the filesystem (skips syscalls on node_modules/.git/etc.).
        if isAlwaysIgnored(relativePath) {
            return .hardIgnored(relativePath)
        }

        if !rootValid {
            return .invalid(.skipped(
                sortKey: relativePath,
                skippedFile: WorkspaceSearchSkippedFile(relativePath: relativePath, reason: .symlinkEscape)
            ))
        }

        // Fast path: entries from real `WorkspaceDirectoryScanner` already verified VREG + no-follow ancestors.
        if entry.mutationExpectation?.kind == .regularFile, hasMarkdownExtension(relativePath) {
            return .candidate(relativePath)
        }

        // Fast 1-syscall check: `openat(O_EVTONLY | O_NOFOLLOW_ANY)` proves zero symlinks along `relativePath`.
        let fastResult: FastProbeResult = rootAuthority.withRetainedRootDescriptor { rootFD in
            let raw = relativePath.withCStringPreservingErrno {
                Darwin.openat(rootFD, $0, O_EVTONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
            }
            if let fd = OwnedFD(taking: raw) {
                var st = stat()
                guard Darwin.fstat(fd.rawValue, &st) == 0 else { return .needsCanonicalization }
                return DarwinFS.isRegularFile(st) ? .regularNoSymlinks : .notRegularFile
            }
            let code = errno
            if code == ENOENT || code == ENOTDIR { return .missing }
            return .needsCanonicalization
        }

        switch fastResult {
        case .regularNoSymlinks, .missing:
            guard hasMarkdownExtension(relativePath) else {
                return .invalid(.skipped(
                    sortKey: relativePath,
                    skippedFile: WorkspaceSearchSkippedFile(
                        relativePath: relativePath,
                        reason: .unsupportedPhysicalFileKind
                    )
                ))
            }
            return .candidate(relativePath)
        case .notRegularFile:
            return .invalid(.skipped(
                sortKey: relativePath,
                skippedFile: WorkspaceSearchSkippedFile(
                    relativePath: relativePath,
                    reason: .unsupportedPhysicalFileKind
                )
            ))
        case .needsCanonicalization:
            break
        }

        // Symlink or permission edge case: run full canonicalization.
        let canonicalLocation: WorkspaceFileSystemLocation
        do {
            canonicalLocation = try rootAuthority.canonicalizedLocation(relativePath: relativePath)
        } catch WorkspaceAnchoredFileSystemError.missing {
            canonicalLocation = try rootAuthority.location(relativePath: relativePath)
        } catch WorkspaceAnchoredFileSystemError.cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .invalid(.skipped(
                sortKey: relativePath,
                skippedFile: WorkspaceSearchSkippedFile(relativePath: relativePath, reason: skipReason(for: error))
            ))
        }

        let canonicalRelativePath = canonicalLocation.relativePath
        guard hasMarkdownExtension(canonicalRelativePath) else {
            return .invalid(.skipped(
                sortKey: relativePath,
                skippedFile: WorkspaceSearchSkippedFile(
                    relativePath: relativePath,
                    reason: .unsupportedPhysicalFileKind
                )
            ))
        }
        if isAlwaysIgnored(canonicalRelativePath) {
            return .hardIgnored(canonicalRelativePath)
        }
        return .candidate(canonicalRelativePath)
    }

    private enum FastProbeResult {
        case regularNoSymlinks, missing, notRegularFile, needsCanonicalization
    }

    private enum EntryClassification {
        case invalid(WorkspaceSearchCandidatePlanItem)
        case hardIgnored(String)
        case candidate(String)
    }

    private static func compare(_ first: WorkspaceFileSnapshot.Entry, _ second: WorkspaceFileSnapshot.Entry) -> Bool {
        let firstKey = WorkspacePathByteKey(first.relativePath)
        let secondKey = WorkspacePathByteKey(second.relativePath)
        if firstKey != secondKey { return firstKey < secondKey }
        return (first.identity ?? "") < (second.identity ?? "")
    }

    private static func planItemRank(_ item: WorkspaceSearchCandidatePlanItem) -> Int {
        switch item {
        case .candidate: 0
        case .skipped: 1
        case .ignored: 2
        }
    }

    private static func comparePlanItems(
        _ first: WorkspaceSearchCandidatePlanItem,
        _ second: WorkspaceSearchCandidatePlanItem
    ) -> Bool {
        let firstKey = WorkspacePathByteKey(first.sortKey)
        let secondKey = WorkspacePathByteKey(second.sortKey)
        return firstKey == secondKey ? planItemRank(first) < planItemRank(second) : firstKey < secondKey
    }

    private static func skipReason(for error: Error) -> WorkspaceSearchSkipReason {
        switch error {
        case WorkspaceRootContainmentError.emptyRelativePath: .emptyPath
        case WorkspaceRootContainmentError.absolutePath: .absolutePath
        case WorkspaceRootContainmentError.traversal: .pathTraversal
        case WorkspaceRootContainmentError.symlinkEscape, WorkspaceRootContainmentError.fileOutsideRoot: .symlinkEscape
        case WorkspaceAnchoredFileSystemError.symbolicLink,
             WorkspaceAnchoredFileSystemError.changedIdentity,
             WorkspaceAnchoredFileSystemError.namespaceChanged:
            .symlinkEscape
        case WorkspaceAnchoredFileSystemError.notRegularFile: .unsupportedPhysicalFileKind
        case WorkspaceAnchoredFileSystemError.unreadable: .unreadable
        default: .pathTraversal
        }
    }

    static func hasMarkdownExtension(_ path: String) -> Bool {
        let utf8 = path.utf8
        guard let dot = utf8.lastIndex(of: 0x2E) else { return false }
        if let slash = utf8.lastIndex(of: 0x2F), dot <= slash { return false }
        let afterDot = utf8.index(after: dot)
        guard afterDot < utf8.endIndex else { return false }
        return FileKind(fileExtension: String(path[afterDot...])) != nil
    }

    private static func isAlwaysIgnored(_ relativePath: String) -> Bool {
        for component in relativePath.splitOnPathSeparator(omittingEmptySubsequences: true) {
            if component.utf8.first == 0x2E { return true }
            let name = String(component)
            if WorkspaceIgnoredDirectories.contains(name) { return true }
            if let dot = component.utf8.lastIndex(of: 0x2E), dot != component.startIndex {
                let ext = WorkspaceIgnoredDirectories
                    .asciiLowercased(String(component[component.utf8.index(after: dot)...]))
                if packageExtensions.contains(ext) { return true }
            }
        }
        return false
    }

    private static let packageExtensions: Set<String> = [
        "app", "bundle", "framework", "kext", "mdimporter", "pkg", "plugin", "playground", "xcodeproj", "xcworkspace",
    ]
}
