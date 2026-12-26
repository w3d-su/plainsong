import Darwin
import Foundation
import MarkdownCore
import WorkspaceCore

struct WorkspaceSearchCandidatePlan: Sendable {
    let items: [WorkspaceSearchCandidatePlanItem]
    let candidateFileCount, ignoredFileCount: Int
}

enum WorkspaceSearchCandidatePlanItem: Sendable {
    case ignored(String), skipped(WorkspaceSearchSkippedFile)
    case candidate(sortKey: String, candidate: WorkspaceSearchCandidate)

    var sortKey: String {
        switch self {
        case let .ignored(path): path
        case let .skipped(file): file.relativePath
        case let .candidate(key, _): key
        }
    }

    var rank: Int {
        switch self {
        case .candidate: 0
        case .skipped: 1
        case .ignored: 2
        }
    }

    static func skip(_ path: String, _ reason: WorkspaceSearchSkipReason) -> Self {
        .skipped(.init(relativePath: path, reason: reason))
    }

    static func cand(_ path: String) -> Self {
        .candidate(sortKey: path, candidate: .init(relativePath: path, overlay: nil))
    }
}

struct WorkspaceSearchCandidate: Sendable {
    let relativePath: String
    let overlay: WorkspaceSearchOverlay?
}

enum WorkspaceSearchCandidatePlanner {
    private enum Probe { case ok, notFile, canonicalize }
    private static let packageExts: Set<String> = [
        "app", "bundle", "framework", "kext", "mdimporter", "pkg", "plugin", "playground", "xcodeproj", "xcworkspace",
    ]

    static func makePlan(
        request: WorkspaceSearchRequest, reader: any WorkspaceSearchFileReading
    ) async throws -> WorkspaceSearchCandidatePlan {
        let base = try await makeBasePlan(
            snapshot: request.snapshot, rootAuthority: request.rootAuthority, limits: request.limits, reader: reader
        )
        return bindOverlays(request.dirtyOverlays, to: base)
    }

    /// Produces an overlay-independent plan so it can be cached per `(rootAuthority, workspaceGeneration)`.
    static func makeBasePlan(
        snapshot: WorkspaceFileSnapshot, rootAuthority: WorkspaceFileSystemRootAuthority,
        limits: WorkspaceSearchLimits, reader: any WorkspaceSearchFileReading
    ) async throws -> WorkspaceSearchCandidatePlan {
        let entries = snapshot.entries.filter(\.kind.isEditableMarkdown).sorted { lhs, rhs in
            let lk = WorkspacePathByteKey(lhs.relativePath), rk = WorkspacePathByteKey(rhs.relativePath)
            return lk != rk ? lk < rk : (lhs.identity ?? "") < (rhs.identity ?? "")
        }
        let rootValid = try validateRoot(rootAuthority)
        let classified = try await classifyAll(entries, root: rootAuthority, rootValid: rootValid, limits: limits)
        return try await assemble(classified, root: rootAuthority, limits: limits, reader: reader)
    }

    static func bindOverlays(
        _ overlays: WorkspaceSearchOverlayCollection, to base: WorkspaceSearchCandidatePlan
    ) -> WorkspaceSearchCandidatePlan {
        guard !overlays.overlays.isEmpty else { return base }
        let items = base.items.map { item -> WorkspaceSearchCandidatePlanItem in
            guard case let .candidate(key, cand) = item else { return item }
            return .candidate(
                sortKey: key,
                candidate: .init(relativePath: cand.relativePath, overlay: overlays[cand.relativePath])
            )
        }
        return .init(items: items, candidateFileCount: base.candidateFileCount, ignoredFileCount: base.ignoredFileCount)
    }

    static func hasMarkdownExtension(_ path: String) -> Bool {
        let utf8 = path.utf8
        guard let dot = utf8.lastIndex(of: 0x2E) else { return false }
        if let slash = utf8.lastIndex(of: 0x2F), dot <= slash { return false }
        let after = utf8.index(after: dot)
        return after < utf8.endIndex && FileKind(fileExtension: String(path[after...])) != nil
    }

    private static func validateRoot(_ root: WorkspaceFileSystemRootAuthority) throws -> Bool {
        do { try root.validateCanonicalBinding(); return true } catch {
            if error is CancellationError || (error as? WorkspaceAnchoredFileSystemError) == .cancelled {
                throw CancellationError()
            }
            return false
        }
    }

    private static func assemble(
        _ classified: [WorkspaceSearchCandidatePlanItem], root: WorkspaceFileSystemRootAuthority,
        limits: WorkspaceSearchLimits, reader: any WorkspaceSearchFileReading
    ) async throws -> WorkspaceSearchCandidatePlan {
        var items: [WorkspaceSearchCandidatePlanItem] = [], validPaths: [String] = []
        var seenCand = Set<WorkspacePathByteKey>(), seenIgn = Set<WorkspacePathByteKey>(), ignored = 0
        for item in classified {
            switch item {
            case .skipped: items.append(item)
            case let .ignored(path):
                if seenIgn.insert(WorkspacePathByteKey(path)).inserted { items.append(item); ignored += 1 }
            case let .candidate(_, cand):
                if seenCand.insert(WorkspacePathByteKey(cand.relativePath))
                    .inserted { validPaths.append(cand.relativePath) }
            }
        }
        let policy = try await WorkspaceSearchIgnorePolicy.load(
            rootAuthority: root, candidatePaths: validPaths, limits: limits, reader: reader
        )
        try Task.checkCancellation()
        items.reserveCapacity(items.count + validPaths.count)
        for path in validPaths {
            if policy.isIgnored(relativePath: path) {
                items.append(.ignored(path)); ignored += 1
            } else {
                items.append(.cand(path))
            }
        }
        items.sort { lhs, rhs in
            let lk = WorkspacePathByteKey(lhs.sortKey), rk = WorkspacePathByteKey(rhs.sortKey)
            return lk == rk ? lhs.rank < rhs.rank : lk < rk
        }
        return .init(items: items, candidateFileCount: items.count, ignoredFileCount: ignored)
    }

    private static func classifyAll(
        _ entries: [WorkspaceFileSnapshot.Entry], root: WorkspaceFileSystemRootAuthority,
        rootValid: Bool, limits: WorkspaceSearchLimits
    ) async throws -> [WorkspaceSearchCandidatePlanItem] {
        let workers = min(4, limits.maximumConcurrentReads)
        guard entries.count >= 64, workers > 1 else {
            return try entries.map { try classify($0, root: root, rootValid: rootValid) }
        }
        let step = (entries.count + workers - 1) / workers
        return try await withThrowingTaskGroup(of: (Int, [WorkspaceSearchCandidatePlanItem]).self) { group in
            for start in stride(from: 0, to: entries.count, by: step) {
                let slice = entries[start ..< min(start + step, entries.count)]
                group.addTask { try (start / step, slice.map { try classify($0, root: root, rootValid: rootValid) }) }
            }
            var batches = Array(repeating: [WorkspaceSearchCandidatePlanItem](), count: workers)
            for try await (idx, batch) in group {
                batches[idx] = batch
            }
            return batches.flatMap { $0 }
        }
    }

    private static func classify(
        _ entry: WorkspaceFileSnapshot.Entry, root: WorkspaceFileSystemRootAuthority, rootValid: Bool
    ) throws -> WorkspaceSearchCandidatePlanItem {
        try Task.checkCancellation()
        let path: String
        do { path = try WorkspaceRootContainment.normalizedRelativePath(entry.relativePath) } catch {
            return .skip(entry.relativePath, skipReason(for: error))
        }
        if isAlwaysIgnored(path) { return .ignored(path) }
        guard rootValid else { return .skip(path, .symlinkEscape) }
        if entry.mutationExpectation?.kind == .regularFile, hasMarkdownExtension(path) { return .cand(path) }
        switch fastProbe(path, root: root) {
        case .ok where hasMarkdownExtension(path): return .cand(path)
        case .ok, .notFile: return .skip(path, .unsupportedPhysicalFileKind)
        case .canonicalize: return try classifyCanonicalized(path, root: root)
        }
    }

    private static func fastProbe(_ path: String, root: WorkspaceFileSystemRootAuthority) -> Probe {
        root.withRetainedRootDescriptor { rootFD in
            let raw = path
                .withCStringPreservingErrno { Darwin.openat(rootFD, $0, O_EVTONLY | O_NOFOLLOW_ANY | O_CLOEXEC) }
            if let fd = OwnedFD(taking: raw) {
                var st = stat()
                guard Darwin.fstat(fd.rawValue, &st) == 0 else { return .canonicalize }
                return DarwinFS.isRegularFile(st) ? .ok : .notFile
            }
            return (errno == ENOENT || errno == ENOTDIR) ? .ok : .canonicalize
        }
    }

    private static func classifyCanonicalized(
        _ path: String, root: WorkspaceFileSystemRootAuthority
    ) throws -> WorkspaceSearchCandidatePlanItem {
        let loc: WorkspaceFileSystemLocation
        do {
            loc = try root.canonicalizedLocation(relativePath: path)
        } catch WorkspaceAnchoredFileSystemError.missing {
            loc = try root.location(relativePath: path)
        } catch {
            if error is CancellationError || (error as? WorkspaceAnchoredFileSystemError) == .cancelled {
                throw CancellationError()
            }
            return .skip(path, skipReason(for: error))
        }
        guard hasMarkdownExtension(loc.relativePath) else { return .skip(path, .unsupportedPhysicalFileKind) }
        return isAlwaysIgnored(loc.relativePath) ? .ignored(loc.relativePath) : .cand(loc.relativePath)
    }

    private static func skipReason(for error: Error) -> WorkspaceSearchSkipReason {
        switch error {
        case WorkspaceRootContainmentError.emptyRelativePath: .emptyPath
        case WorkspaceRootContainmentError.absolutePath: .absolutePath
        case WorkspaceRootContainmentError.traversal: .pathTraversal
        case WorkspaceRootContainmentError.symlinkEscape, WorkspaceRootContainmentError.fileOutsideRoot,
             WorkspaceAnchoredFileSystemError.symbolicLink, WorkspaceAnchoredFileSystemError.changedIdentity,
             WorkspaceAnchoredFileSystemError.namespaceChanged:
            .symlinkEscape
        case WorkspaceAnchoredFileSystemError.notRegularFile: .unsupportedPhysicalFileKind
        case WorkspaceAnchoredFileSystemError.unreadable: .unreadable
        default: .pathTraversal
        }
    }

    private static func isAlwaysIgnored(_ path: String) -> Bool {
        for part in path.splitOnPathSeparator(omittingEmptySubsequences: true) {
            if part.utf8.first == 0x2E || WorkspaceIgnoredDirectories.contains(String(part)) { return true }
            if let dot = part.utf8.lastIndex(of: 0x2E), dot != part.startIndex {
                let ext = WorkspaceIgnoredDirectories.asciiLowercased(String(part[part.utf8.index(after: dot)...]))
                if packageExts.contains(ext) { return true }
            }
        }
        return false
    }
}
