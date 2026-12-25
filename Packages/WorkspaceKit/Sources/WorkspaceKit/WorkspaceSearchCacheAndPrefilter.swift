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

/// Fast raw UTF-8 validator and needle pre-filter avoiding `String` / `NSString` decoding on non-matching files.
struct RawUTF8Prefilter: Sendable {
    struct UTF8Scan: Sendable {
        let isValid: Bool
        let hasSpecialFoldToASCII: Bool
    }

    private enum Mode: Sendable {
        case exactASCIIBytes([UInt8])
        case asciiCaseInsensitive([UInt8])
        case mustDecode
    }

    private let mode: Mode

    init(query: TextSearchQuery) {
        let utf8 = Array(query.pattern.utf8)
        guard !utf8.isEmpty, !utf8.contains(where: { $0 >= 0x80 }) else {
            mode = .mustDecode
            return
        }
        let isCaseSensitive: Bool = switch query.caseSensitivity {
        case .sensitive: true
        case .insensitive: false
        case .smart: utf8.contains { $0 >= 0x41 && $0 <= 0x5A }
        }
        mode = isCaseSensitive
            ? .exactASCIIBytes(utf8)
            : .asciiCaseInsensitive(utf8.map { ($0 >= 0x41 && $0 <= 0x5A) ? ($0 | 0x20) : $0 })
    }

    func mightMatch(_ data: Data, hasSpecialFoldToASCII: Bool) -> Bool {
        switch mode {
        case .mustDecode:
            return true
        case let .exactASCIIBytes(needle):
            return containsExactBytes(needle, in: data)
        case let .asciiCaseInsensitive(lowerNeedle):
            guard !hasSpecialFoldToASCII else { return true }
            return containsASCIICaseInsensitive(lowerNeedle, in: data)
        }
    }

    private func containsExactBytes(_ needle: [UInt8], in data: Data) -> Bool {
        guard data.count >= needle.count else { return false }
        return data.withUnsafeBytes { haystack in
            needle.withUnsafeBytes { target in
                guard let hayBase = haystack.baseAddress, let targetBase = target.baseAddress else { return false }
                return Darwin.memmem(hayBase, haystack.count, targetBase, target.count) != nil
            }
        }
    }

    private func containsASCIICaseInsensitive(_ lowerNeedle: [UInt8], in data: Data) -> Bool {
        let needleCount = lowerNeedle.count
        guard data.count >= needleCount else { return false }
        let firstLower = lowerNeedle[0]
        let firstUpper = (firstLower >= 0x61 && firstLower <= 0x7A) ? (firstLower & ~0x20) : firstLower
        return data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let limit = bytes.count - needleCount
            for idx in 0 ... limit where bytes[idx] == firstLower || bytes[idx] == firstUpper {
                if matchesRemainingCaseInsensitive(bytes, at: idx, lowerNeedle: lowerNeedle) {
                    return true
                }
            }
            return false
        }
    }

    private func matchesRemainingCaseInsensitive(
        _ bytes: UnsafeBufferPointer<UInt8>,
        at start: Int,
        lowerNeedle: [UInt8]
    ) -> Bool {
        for offset in 1 ..< lowerNeedle.count {
            var ch = bytes[start + offset]
            if ch >= 0x41, ch <= 0x5A { ch |= 0x20 }
            if ch != lowerNeedle[offset] { return false }
        }
        return true
    }

    /// Validates RFC 3629 UTF-8 with an 8-byte ASCII fast path and detects ASCII-folding Unicode scalars.
    static func scanUTF8(_ data: Data) -> UTF8Scan {
        data.withUnsafeBytes { raw in
            let count = raw.count
            guard count > 0, let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return UTF8Scan(isValid: true, hasSpecialFoldToASCII: false)
            }
            var hasSpecial = false
            var index = 0
            while index < count {
                index = advanceASCIIWords(raw, from: index, count: count)
                guard index < count else { break }
                guard let step = consumeUTF8Scalar(base, at: index, count: count) else {
                    return UTF8Scan(isValid: false, hasSpecialFoldToASCII: false)
                }
                if step.specialFold { hasSpecial = true }
                index += step.length
            }
            return UTF8Scan(isValid: true, hasSpecialFoldToASCII: hasSpecial)
        }
    }

    private static func advanceASCIIWords(_ raw: UnsafeRawBufferPointer, from start: Int, count: Int) -> Int {
        var index = start
        while index + 8 <= count {
            let word = raw.loadUnaligned(fromByteOffset: index, as: UInt64.self)
            if (word & 0x8080_8080_8080_8080) != 0 { break }
            index += 8
        }
        return index
    }

    private static func consumeUTF8Scalar(
        _ base: UnsafePointer<UInt8>,
        at index: Int,
        count: Int
    ) -> (length: Int, specialFold: Bool)? {
        let lead = base[index]
        if lead < 0x80 { return (1, false) }
        if lead >= 0xC2, lead <= 0xDF {
            guard index + 1 < count, (base[index + 1] & 0xC0) == 0x80 else { return nil }
            let next = base[index + 1]
            let special = (lead == 0xC3 && next == 0x9F)
                || (lead == 0xC4 && (next == 0xB0 || next == 0xB1))
                || (lead == 0xC5 && next == 0xBF)
            return (2, special)
        }
        if lead >= 0xE0, lead <= 0xEF {
            guard index + 2 < count else { return nil }
            let byte1 = base[index + 1]
            let byte2 = base[index + 2]
            guard (byte1 & 0xC0) == 0x80, (byte2 & 0xC0) == 0x80 else { return nil }
            if (lead == 0xE0 && byte1 < 0xA0) || (lead == 0xED && byte1 >= 0xA0) { return nil }
            let special = (lead == 0xE2 && byte1 == 0x84 && byte2 == 0xAA)
                || (lead == 0xE1 && byte1 == 0xBA && byte2 == 0x9E)
            return (3, special)
        }
        if lead >= 0xF0, lead <= 0xF4 {
            guard index + 3 < count else { return nil }
            let byte1 = base[index + 1]
            let byte2 = base[index + 2]
            let byte3 = base[index + 3]
            guard (byte1 & 0xC0) == 0x80, (byte2 & 0xC0) == 0x80, (byte3 & 0xC0) == 0x80 else { return nil }
            if (lead == 0xF0 && byte1 < 0x90) || (lead == 0xF4 && byte1 >= 0x90) { return nil }
            return (4, false)
        }
        return nil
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

    private func readOverlay(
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

    private func readDisk(
        candidate: WorkspaceSearchCandidate,
        planIndex: Int
    ) async throws -> SearchWorkerOutcome {
        let pathKey = WorkspacePathByteKey(candidate.relativePath)
        if let cache, let planKey, let cached = cache.lookupFile(pathKey: pathKey, planKey: planKey) {
            return evaluateDiskBytes(
                cached.data,
                utf8Scan: cached.utf8Scan,
                candidate: candidate,
                planIndex: planIndex,
                fileAuthority: { [rootAuthority = request.rootAuthority] in
                    (try? rootAuthority.location(relativePath: candidate.relativePath))
                        .map { WorkspaceSearchFileAuthority(location: $0, identity: cached.identity) }
                },
                diskBytes: nil
            )
        }

        let readLimit = fileSizeLimit < Int.max ? fileSizeLimit + 1 : fileSizeLimit
        let data: Data
        let authorityProvider: () -> WorkspaceSearchFileAuthority?

        if cache != nil {
            // Fast 3-syscall production disk read directly via retained root FD (zero URL allocation on misses).
            let result: WorkspaceAnchoredFileSystem.ReadResult
            do {
                result = try readFastWithRetries(relativePath: candidate.relativePath, maximumByteCount: readLimit)
            } catch let error as CancellationError {
                throw error
            } catch {
                return .skipped(planIndex, candidate.relativePath, Self.skipReason(for: error), diskBytes: 0)
            }
            data = result.data
            let identity = result.metadata.identity
            authorityProvider = { [rootAuthority = request.rootAuthority] in
                (try? rootAuthority.location(relativePath: candidate.relativePath))
                    .map { WorkspaceSearchFileAuthority(location: $0, identity: identity) }
            }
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
                data, utf8Scan: utf8Scan, candidate: candidate, planIndex: planIndex,
                fileAuthority: authorityProvider, diskBytes: data.count
            )
        }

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
        data = readResult.data
        guard data.count <= fileSizeLimit else {
            return .skipped(
                planIndex, candidate.relativePath, .oversized(byteCount: data.count), diskBytes: data.count
            )
        }
        let utf8Scan = RawUTF8Prefilter.scanUTF8(data)
        return evaluateDiskBytes(
            data, utf8Scan: utf8Scan, candidate: candidate, planIndex: planIndex,
            fileAuthority: { readResult.fileAuthority }, diskBytes: data.count
        )
    }

    private func readFastWithRetries(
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

    private func evaluateDiskBytes(
        _ data: Data,
        utf8Scan: RawUTF8Prefilter.UTF8Scan,
        candidate: WorkspaceSearchCandidate,
        planIndex: Int,
        fileAuthority: () -> WorkspaceSearchFileAuthority?,
        diskBytes: Int?
    ) -> SearchWorkerOutcome {
        guard utf8Scan.isValid else {
            return .skipped(planIndex, candidate.relativePath, .invalidUTF8, diskBytes: diskBytes)
        }
        if accountingOnly.isSet { return .noMatch(planIndex, diskBytes: diskBytes) }
        if runMatchingInWorker {
            guard prefilter.mightMatch(data, hasSpecialFoldToASCII: utf8Scan.hasSpecialFoldToASCII) else {
                return .noMatch(planIndex, diskBytes: diskBytes)
            }
            guard let text = String(bytes: data, encoding: .utf8) else {
                return .skipped(planIndex, candidate.relativePath, .invalidUTF8, diskBytes: diskBytes)
            }
            let matches = TextSearchEngine.matches(in: text, query: request.query, limit: perFileMatcherLimit)
            let fingerprint = matches.isEmpty ? nil : WorkspaceSearchContentFingerprint(utf8Data: data)
            let authority = matches.isEmpty ? nil : fileAuthority()
            return SearchWorkerOutcome(
                planIndex: planIndex,
                payload: .matched(
                    relativePath: candidate.relativePath,
                    matches: matches,
                    fingerprint: fingerprint,
                    fileAuthority: authority
                ),
                diskReadByteCount: diskBytes
            )
        }
        guard let text = String(bytes: data, encoding: .utf8) else {
            return .skipped(planIndex, candidate.relativePath, .invalidUTF8, diskBytes: diskBytes)
        }
        return SearchWorkerOutcome(
            planIndex: planIndex,
            payload: .deferredText(text: text, relativePath: candidate.relativePath, fileAuthority: fileAuthority()),
            diskReadByteCount: diskBytes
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

final class SearchAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() {
        lock.withLock { flag = true }
    }

    var isSet: Bool {
        lock.withLock { flag }
    }
}

struct SearchWorkerOutcome: Sendable {
    let planIndex: Int
    let payload: SearchWorkerPayload
    let diskReadByteCount: Int?

    static func skipped(
        _ planIndex: Int,
        _ relativePath: String,
        _ reason: WorkspaceSearchSkipReason,
        diskBytes: Int?
    ) -> SearchWorkerOutcome {
        SearchWorkerOutcome(
            planIndex: planIndex,
            payload: .skipped(WorkspaceSearchSkippedFile(relativePath: relativePath, reason: reason)),
            diskReadByteCount: diskBytes
        )
    }

    static func noMatch(_ planIndex: Int, diskBytes: Int?) -> SearchWorkerOutcome {
        SearchWorkerOutcome(planIndex: planIndex, payload: .noMatch, diskReadByteCount: diskBytes)
    }
}

enum SearchWorkerPayload: Sendable {
    case skipped(WorkspaceSearchSkippedFile)
    case noMatch
    case matched(
        relativePath: String,
        matches: [TextSearchMatch],
        fingerprint: WorkspaceSearchContentFingerprint?,
        fileAuthority: WorkspaceSearchFileAuthority?
    )
    case deferredText(text: String, relativePath: String, fileAuthority: WorkspaceSearchFileAuthority?)
}
