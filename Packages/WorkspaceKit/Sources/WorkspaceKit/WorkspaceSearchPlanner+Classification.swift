import Darwin
import Foundation
import WorkspaceCore

extension WorkspaceSearchCandidatePlanner {
    private enum FastProbeResult {
        case regularNoSymlinks, missing, notRegularFile, needsCanonicalization
    }

    static func classifyEntries(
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
        let relativePath: String
        do {
            relativePath = try WorkspaceRootContainment.normalizedRelativePath(entry.relativePath)
        } catch {
            return skippedClassification(
                sortKey: entry.relativePath,
                path: entry.relativePath,
                reason: skipReason(for: error)
            )
        }

        // Check lexical hard-ignores BEFORE touching the filesystem (skips syscalls on node_modules/.git/etc.).
        if isAlwaysIgnored(relativePath) {
            return .hardIgnored(relativePath)
        }
        guard rootValid else {
            return skippedClassification(sortKey: relativePath, path: relativePath, reason: .symlinkEscape)
        }
        // Fast path: entries from real `WorkspaceDirectoryScanner` already verified VREG + no-follow ancestors.
        if entry.mutationExpectation?.kind == .regularFile, hasMarkdownExtension(relativePath) {
            return .candidate(relativePath)
        }

        switch fastProbeRegularFile(relativePath: relativePath, rootAuthority: rootAuthority) {
        case .regularNoSymlinks, .missing:
            guard hasMarkdownExtension(relativePath) else {
                return skippedClassification(
                    sortKey: relativePath, path: relativePath, reason: .unsupportedPhysicalFileKind
                )
            }
            return .candidate(relativePath)
        case .notRegularFile:
            return skippedClassification(
                sortKey: relativePath, path: relativePath, reason: .unsupportedPhysicalFileKind
            )
        case .needsCanonicalization:
            return try classifyCanonicalized(relativePath: relativePath, rootAuthority: rootAuthority)
        }
    }

    /// Fast 1-syscall check: `openat(O_EVTONLY | O_NOFOLLOW_ANY)` proves zero symlinks along `relativePath`.
    private static func fastProbeRegularFile(
        relativePath: String,
        rootAuthority: WorkspaceFileSystemRootAuthority
    ) -> FastProbeResult {
        rootAuthority.withRetainedRootDescriptor { rootFD in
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
    }

    private static func classifyCanonicalized(
        relativePath: String,
        rootAuthority: WorkspaceFileSystemRootAuthority
    ) throws -> EntryClassification {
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
            return skippedClassification(sortKey: relativePath, path: relativePath, reason: skipReason(for: error))
        }

        let canonicalRelativePath = canonicalLocation.relativePath
        guard hasMarkdownExtension(canonicalRelativePath) else {
            return skippedClassification(
                sortKey: relativePath, path: relativePath, reason: .unsupportedPhysicalFileKind
            )
        }
        if isAlwaysIgnored(canonicalRelativePath) {
            return .hardIgnored(canonicalRelativePath)
        }
        return .candidate(canonicalRelativePath)
    }

    private static func skippedClassification(
        sortKey: String,
        path: String,
        reason: WorkspaceSearchSkipReason
    ) -> EntryClassification {
        .invalid(.skipped(
            sortKey: sortKey,
            skippedFile: WorkspaceSearchSkippedFile(relativePath: path, reason: reason)
        ))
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
