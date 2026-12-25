import Darwin
import Foundation
import MarkdownCore

/// Bounded per-service cache for plans and raw UTF-8 file bytes keyed by `(rootAuthority, workspaceGeneration)`.
final class WorkspaceSearchCache: @unchecked Sendable {
    private static let maxSlabBytes = 32 * 1024 * 1024

    struct PlanKey: Equatable {
        let physicalIdentity: WorkspaceFileSystemIdentity
        let canonicalRootPath: WorkspacePathByteKey
        let workspaceGeneration: UInt64
        let snapshotEntryCount: Int
        let snapshotHash: Int
        let limits: WorkspaceSearchLimits
    }

    struct CachedFile {
        let data: Data
        let identity: WorkspaceFileSystemIdentity
        let utf8Scan: RawUTF8Prefilter.UTF8Scan
    }

    private let lock = NSLock()
    private var key: PlanKey?
    private var basePlan: WorkspaceSearchCandidatePlan?
    private var files: [WorkspacePathByteKey: CachedFile] = [:]
    private var slabBytes = 0

    static func makeKey(for request: WorkspaceSearchRequest) -> PlanKey {
        var hasher = Hasher()
        hasher.combine(request.snapshot.entries.count)
        for entry in request.snapshot.entries {
            hasher.combine(entry.relativePath)
            hasher.combine(entry.identity)
        }
        return PlanKey(
            physicalIdentity: request.rootAuthority.physicalIdentity,
            canonicalRootPath: WorkspacePathByteKey(request.rootAuthority.canonicalRootURL.path(percentEncoded: false)),
            workspaceGeneration: request.workspaceGeneration,
            snapshotEntryCount: request.snapshot.entries.count,
            snapshotHash: hasher.finalize(),
            limits: request.limits
        )
    }

    func lookupPlan(for planKey: PlanKey) -> WorkspaceSearchCandidatePlan? {
        lock.withLock { key == planKey ? basePlan : nil }
    }

    func storePlan(_ plan: WorkspaceSearchCandidatePlan, for planKey: PlanKey) {
        lock.withLock {
            if key != planKey {
                key = planKey
                files.removeAll(keepingCapacity: true)
                slabBytes = 0
            }
            basePlan = plan
        }
    }

    func lookupFile(pathKey: WorkspacePathByteKey, planKey: PlanKey) -> CachedFile? {
        lock.withLock { key == planKey ? files[pathKey] : nil }
    }

    func storeFile(_ entry: CachedFile, pathKey: WorkspacePathByteKey, planKey: PlanKey) {
        lock.withLock {
            guard key == planKey,
                  files[pathKey] == nil,
                  slabBytes + entry.data.count <= Self.maxSlabBytes
            else { return }
            files[pathKey] = entry
            slabBytes += entry.data.count
        }
    }
}

/// Read-only runtime parameters shared across every worker in one `WorkspaceSearchPipeline.execute` run.
struct SearchRunConfig: Sendable {
    let request: WorkspaceSearchRequest
    let reader: any WorkspaceSearchFileReading
    let cache: WorkspaceSearchCache?
    let planKey: WorkspaceSearchCache.PlanKey?
    let prefilter: RawUTF8Prefilter
    let accountingOnly: SearchAtomicFlag
    let runMatchingInWorker: Bool
    let perFileMatcherLimit: Int
    let failureInjector: WorkspaceSearchPipelineFailureInjector
    let context: WorkspaceSearchContext

    var fileSizeLimit: Int {
        max(0, request.limits.maximumFileSizeBytes)
    }

    var globalMatchLimit: Int {
        max(0, request.limits.maximumMatchesPerQuery)
    }

    var concurrencyLimit: Int {
        max(1, request.limits.maximumConcurrentReads)
    }

    func canBatchExecute(candidatesCount: Int) -> Bool {
        cache != nil && runMatchingInWorker && candidatesCount >= 64
    }

    /// Reads cached bytes directly or opens through the 3-syscall `openat(O_NOFOLLOW_ANY)` path
    /// without constructing intermediate `URL` / `WorkspaceFileSystemLocation` objects unless a
    /// file actually matches and publishes a `WorkspaceSearchFileResult`.
    func readAndMatch(candidate: WorkspaceSearchCandidate, at planIndex: Int) async throws -> SearchWorkerOutcome {
        try Task.checkCancellation()
        guard WorkspaceSearchCandidatePlanner.hasMarkdownExtension(candidate.relativePath) else {
            return .skipped(planIndex, candidate.relativePath, .unsupportedPhysicalFileKind, diskBytes: nil)
        }
        if let overlay = candidate.overlay {
            let location: WorkspaceFileSystemLocation
            do {
                location = try request.rootAuthority.location(relativePath: candidate.relativePath)
            } catch {
                return .skipped(planIndex, candidate.relativePath, .symlinkEscape, diskBytes: nil)
            }
            return try await readOverlay(
                candidate: candidate, overlay: overlay, location: location, planIndex: planIndex
            )
        }
        return try await readDisk(candidate: candidate, planIndex: planIndex)
    }
}

private extension SearchRunConfig {
    struct DiskPayload {
        let data: Data
        let utf8Scan: RawUTF8Prefilter.UTF8Scan
        let candidate: WorkspaceSearchCandidate
        let planIndex: Int
        let diskBytes: Int?
    }

    func readOverlay(
        candidate: WorkspaceSearchCandidate,
        overlay: WorkspaceSearchOverlay,
        location: WorkspaceFileSystemLocation,
        planIndex: Int
    ) async throws -> SearchWorkerOutcome {
        do {
            let authority = try await reader.validateFileAuthority(at: location)
            try Task.checkCancellation()
            let byteCount = overlay.text.utf8.count
            guard byteCount <= fileSizeLimit else {
                return .skipped(planIndex, candidate.relativePath, .oversized(byteCount: byteCount), diskBytes: nil)
            }
            guard runMatchingInWorker else {
                return SearchWorkerOutcome(
                    planIndex: planIndex,
                    payload: .deferredText(
                        text: overlay.text,
                        relativePath: candidate.relativePath,
                        fileAuthority: authority
                    ),
                    diskReadByteCount: nil
                )
            }
            if accountingOnly.isSet { return .noMatch(planIndex, diskBytes: nil) }
            let matches = TextSearchEngine.matches(in: overlay.text, query: request.query, limit: perFileMatcherLimit)
            let fingerprint = matches.isEmpty ? nil : WorkspaceSearchContentFingerprint(text: overlay.text)
            return SearchWorkerOutcome(
                planIndex: planIndex,
                payload: .matched(
                    relativePath: candidate.relativePath,
                    matches: matches,
                    fingerprint: fingerprint,
                    fileAuthority: authority
                ),
                diskReadByteCount: nil
            )
        } catch let error as CancellationError {
            throw error
        } catch {
            return .skipped(planIndex, candidate.relativePath, Self.skipReason(for: error), diskBytes: nil)
        }
    }

    func readDisk(candidate: WorkspaceSearchCandidate, planIndex: Int) async throws -> SearchWorkerOutcome {
        let pathKey = WorkspacePathByteKey(candidate.relativePath)
        if let cache, let planKey, let cached = cache.lookupFile(pathKey: pathKey, planKey: planKey) {
            return evaluateDiskBytes(
                DiskPayload(
                    data: cached.data, utf8Scan: cached.utf8Scan,
                    candidate: candidate, planIndex: planIndex, diskBytes: nil
                ),
                fileAuthority: { [rootAuthority = request.rootAuthority] in
                    (try? rootAuthority.location(relativePath: candidate.relativePath))
                        .map { WorkspaceSearchFileAuthority(location: $0, identity: cached.identity) }
                }
            )
        }
        let readLimit = fileSizeLimit < Int.max ? fileSizeLimit + 1 : fileSizeLimit
        if cache != nil {
            return try readDiskFastPath(
                candidate: candidate, pathKey: pathKey, planIndex: planIndex, readLimit: readLimit
            )
        }
        return try await readDiskWithReader(candidate: candidate, planIndex: planIndex, readLimit: readLimit)
    }

    /// Fast 3-syscall production disk read directly via retained root FD (zero URL allocation on misses).
    func readDiskFastPath(
        candidate: WorkspaceSearchCandidate,
        pathKey: WorkspacePathByteKey,
        planIndex: Int,
        readLimit: Int
    ) throws -> SearchWorkerOutcome {
        let result: WorkspaceAnchoredFileSystem.ReadResult
        do {
            result = try readFastWithRetries(relativePath: candidate.relativePath, maximumByteCount: readLimit)
        } catch let error as CancellationError {
            throw error
        } catch {
            return .skipped(planIndex, candidate.relativePath, Self.skipReason(for: error), diskBytes: 0)
        }
        let data = result.data
        let identity = result.metadata.identity
        guard data.count <= fileSizeLimit else {
            return .skipped(
                planIndex, candidate.relativePath, .oversized(byteCount: data.count), diskBytes: data.count
            )
        }
        let utf8Scan = RawUTF8Prefilter.scanUTF8(data)
        if let cache, let planKey {
            cache.storeFile(
                .init(data: data, identity: identity, utf8Scan: utf8Scan), pathKey: pathKey, planKey: planKey
            )
        }
        return evaluateDiskBytes(
            DiskPayload(
                data: data,
                utf8Scan: utf8Scan,
                candidate: candidate,
                planIndex: planIndex,
                diskBytes: data.count
            ),
            fileAuthority: { [rootAuthority = request.rootAuthority] in
                (try? rootAuthority.location(relativePath: candidate.relativePath))
                    .map { WorkspaceSearchFileAuthority(location: $0, identity: identity) }
            }
        )
    }

    func readDiskWithReader(
        candidate: WorkspaceSearchCandidate,
        planIndex: Int,
        readLimit: Int
    ) async throws -> SearchWorkerOutcome {
        let location: WorkspaceFileSystemLocation
        do {
            location = try request.rootAuthority.location(relativePath: candidate.relativePath)
        } catch {
            return .skipped(planIndex, candidate.relativePath, .symlinkEscape, diskBytes: nil)
        }
        let readResult: WorkspaceSearchFileReadResult
        do {
            readResult = try await reader.readFileWithAuthority(at: location, maximumByteCount: readLimit)
            try Task.checkCancellation()
        } catch let error as CancellationError {
            throw error
        } catch {
            return .skipped(planIndex, candidate.relativePath, Self.skipReason(for: error), diskBytes: 0)
        }
        let data = readResult.data
        guard data.count <= fileSizeLimit else {
            return .skipped(
                planIndex, candidate.relativePath, .oversized(byteCount: data.count), diskBytes: data.count
            )
        }
        let utf8Scan = RawUTF8Prefilter.scanUTF8(data)
        return evaluateDiskBytes(
            DiskPayload(
                data: data,
                utf8Scan: utf8Scan,
                candidate: candidate,
                planIndex: planIndex,
                diskBytes: data.count
            ),
            fileAuthority: { readResult.fileAuthority }
        )
    }

    func readFastWithRetries(
        relativePath: String,
        maximumByteCount: Int
    ) throws -> WorkspaceAnchoredFileSystem.ReadResult {
        for attempt in 0 ..< 3 {
            do {
                return try WorkspaceAnchoredFileSystem.fastReadOnly(
                    rootAuthority: request.rootAuthority,
                    relativePath: relativePath,
                    maximumByteCount: maximumByteCount
                )
            } catch WorkspaceAnchoredFileSystemError.unstable where attempt < 2 {
                continue
            } catch WorkspaceAnchoredFileSystemError.missing {
                throw WorkspaceSearchFileReadError.disappeared
            } catch WorkspaceAnchoredFileSystemError.symbolicLink {
                throw WorkspaceSearchFileReadError.symbolicLink
            } catch WorkspaceAnchoredFileSystemError.notRegularFile {
                throw WorkspaceSearchFileReadError.notRegularFile
            } catch WorkspaceAnchoredFileSystemError.cancelled {
                throw CancellationError()
            } catch {
                throw WorkspaceSearchFileReadError.unreadable
            }
        }
        throw WorkspaceSearchFileReadError.unreadable
    }

    func evaluateDiskBytes(
        _ disk: DiskPayload,
        fileAuthority: () -> WorkspaceSearchFileAuthority?
    ) -> SearchWorkerOutcome {
        guard disk.utf8Scan.isValid else {
            return .skipped(disk.planIndex, disk.candidate.relativePath, .invalidUTF8, diskBytes: disk.diskBytes)
        }
        if accountingOnly.isSet { return .noMatch(disk.planIndex, diskBytes: disk.diskBytes) }
        if runMatchingInWorker {
            guard prefilter.mightMatch(disk.data, hasSpecialFoldToASCII: disk.utf8Scan.hasSpecialFoldToASCII) else {
                return .noMatch(disk.planIndex, diskBytes: disk.diskBytes)
            }
            guard let text = String(bytes: disk.data, encoding: .utf8) else {
                return .skipped(disk.planIndex, disk.candidate.relativePath, .invalidUTF8, diskBytes: disk.diskBytes)
            }
            let matches = TextSearchEngine.matches(in: text, query: request.query, limit: perFileMatcherLimit)
            let fingerprint = matches.isEmpty ? nil : WorkspaceSearchContentFingerprint(utf8Data: disk.data)
            let authority = matches.isEmpty ? nil : fileAuthority()
            return SearchWorkerOutcome(
                planIndex: disk.planIndex,
                payload: .matched(
                    relativePath: disk.candidate.relativePath,
                    matches: matches,
                    fingerprint: fingerprint,
                    fileAuthority: authority
                ),
                diskReadByteCount: disk.diskBytes
            )
        }
        guard let text = String(bytes: disk.data, encoding: .utf8) else {
            return .skipped(disk.planIndex, disk.candidate.relativePath, .invalidUTF8, diskBytes: disk.diskBytes)
        }
        return SearchWorkerOutcome(
            planIndex: disk.planIndex,
            payload: .deferredText(
                text: text, relativePath: disk.candidate.relativePath, fileAuthority: fileAuthority()
            ),
            diskReadByteCount: disk.diskBytes
        )
    }

    static func skipReason(for error: Error) -> WorkspaceSearchSkipReason {
        if let readError = error as? WorkspaceSearchFileReadError {
            return switch readError {
            case .disappeared: .disappeared
            case .unreadable: .unreadable
            case .symbolicLink: .symlinkEscape
            case .notRegularFile: .unsupportedPhysicalFileKind
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError
        {
            return .disappeared
        }
        if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOENT) {
            return .disappeared
        }
        return .unreadable
    }
}
