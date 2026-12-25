import Darwin
import Foundation
import MarkdownCore

enum WorkspaceSearchPipelineFailurePoint: Equatable, Sendable {
    case afterPlanning
    case afterReadOutcome(Int)
    case beforeMatching(String)
}

struct WorkspaceSearchPipelineFailureInjector: Sendable {
    static let disabled = WorkspaceSearchPipelineFailureInjector(failurePoint: nil)

    let failurePoint: WorkspaceSearchPipelineFailurePoint?
    let checkpointHandler: (@Sendable (WorkspaceSearchPipelineFailurePoint) -> Void)?

    var isDisabled: Bool { failurePoint == nil && checkpointHandler == nil }

    init(
        failurePoint: WorkspaceSearchPipelineFailurePoint?,
        checkpointHandler: (@Sendable (WorkspaceSearchPipelineFailurePoint) -> Void)? = nil
    ) {
        self.failurePoint = failurePoint
        self.checkpointHandler = checkpointHandler
    }

    func checkpoint(_ checkpoint: WorkspaceSearchPipelineFailurePoint) throws {
        checkpointHandler?(checkpoint)
        guard failurePoint == checkpoint else { return }
        throw WorkspaceSearchInjectedProducerError()
    }
}

private struct WorkspaceSearchInjectedProducerError: Error {}

/// Cancellable, deterministic orchestration for MarkdownCore workspace text search.
public struct WorkspaceSearchService: Sendable {
    private let reader: any WorkspaceSearchFileReading
    private let failureInjector: WorkspaceSearchPipelineFailureInjector
    private let cache: WorkspaceSearchCache?

    public init(reader: any WorkspaceSearchFileReading = WorkspaceSearchDiskFileReader()) {
        self.reader = reader
        failureInjector = .disabled
        cache = (reader as? WorkspaceSearchDiskFileReader)?.supportsFastCache == true ? WorkspaceSearchCache() : nil
    }

    init(reader: any WorkspaceSearchFileReading, failurePoint: WorkspaceSearchPipelineFailurePoint) {
        self.reader = reader
        failureInjector = WorkspaceSearchPipelineFailureInjector(failurePoint: failurePoint)
        cache = nil
    }

    init(
        reader: any WorkspaceSearchFileReading,
        checkpointHandler: @escaping @Sendable (WorkspaceSearchPipelineFailurePoint) -> Void
    ) {
        self.reader = reader
        failureInjector = WorkspaceSearchPipelineFailureInjector(failurePoint: nil, checkpointHandler: checkpointHandler)
        cache = nil
    }

    public func events(for request: WorkspaceSearchRequest) -> AsyncStream<WorkspaceSearchEvent> {
        AsyncStream(bufferingPolicy: .unbounded) { continuation in
            let producer = Task(priority: .utility) {
                let access = SecurityScopedAccess.startAccessing(request.rootAuthority.securityScopedURL)
                defer {
                    access.stop()
                    continuation.finish()
                }
                do {
                    try await WorkspaceSearchPipeline(
                        request: request,
                        reader: reader,
                        continuation: continuation,
                        failureInjector: failureInjector,
                        cache: cache
                    ).run()
                } catch {
                    guard !Task.isCancelled else { return }
                    continuation.yield(.failed(
                        WorkspaceSearchContext(
                            rootIdentity: request.rootIdentity,
                            workspaceGeneration: request.workspaceGeneration,
                            queryGeneration: request.queryGeneration
                        ),
                        .unexpectedProducerFailure
                    ))
                }
            }
            continuation.onTermination = { @Sendable _ in producer.cancel() }
        }
    }
}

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
            guard key == planKey, files[pathKey] == nil, slabBytes + entry.data.count <= Self.maxSlabBytes else { return }
            files[pathKey] = entry
            slabBytes += entry.data.count
        }
    }
}

/// Fast raw UTF-8 validator and needle pre-filter avoiding `String` / `NSString` decoding on non-matching files.
struct RawUTF8Prefilter: Sendable {
    struct UTF8Scan: Sendable {
        let isValid: Bool
        /// True if any byte sequence in the buffer is a non-ASCII scalar that case-folds to ASCII (`ß`, `ẞ`, `İ`, `ı`, `ſ`, `K`).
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
        if isCaseSensitive {
            mode = .exactASCIIBytes(utf8)
        } else {
            mode = .asciiCaseInsensitive(utf8.map { ($0 >= 0x41 && $0 <= 0x5A) ? ($0 | 0x20) : $0 })
        }
    }

    func mightMatch(_ data: Data, hasSpecialFoldToASCII: Bool) -> Bool {
        switch mode {
        case .mustDecode:
            return true
        case let .exactASCIIBytes(needle):
            guard data.count >= needle.count else { return false }
            return data.withUnsafeBytes { haystack in
                needle.withUnsafeBytes { target in
                    guard let hBase = haystack.baseAddress, let tBase = target.baseAddress else { return false }
                    return Darwin.memmem(hBase, haystack.count, tBase, target.count) != nil
                }
            }
        case let .asciiCaseInsensitive(lowerNeedle):
            if hasSpecialFoldToASCII { return true }
            let needleCount = lowerNeedle.count
            guard data.count >= needleCount else { return false }
            let firstLower = lowerNeedle[0]
            let firstUpper = (firstLower >= 0x61 && firstLower <= 0x7A) ? (firstLower & ~0x20) : firstLower
            return data.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                let limit = bytes.count - needleCount
                var idx = 0
                while idx <= limit {
                    let b0 = bytes[idx]
                    if b0 == firstLower || b0 == firstUpper {
                        var match = true
                        var offset = 1
                        while offset < needleCount {
                            var ch = bytes[idx + offset]
                            if ch >= 0x41 && ch <= 0x5A { ch |= 0x20 }
                            if ch != lowerNeedle[offset] { match = false; break }
                            offset += 1
                        }
                        if match { return true }
                    }
                    idx += 1
                }
                return false
            }
        }
    }

    /// Validates RFC 3629 UTF-8 with an 8-byte ASCII fast path and detects ASCII-folding Unicode scalars.
    static func scanUTF8(_ data: Data) -> UTF8Scan {
        data.withUnsafeBytes { raw in
            let count = raw.count
            guard count > 0, let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return UTF8Scan(isValid: true, hasSpecialFoldToASCII: false)
            }
            var hasSpecial = false
            var i = 0
            while i < count {
                while i + 8 <= count {
                    let word = raw.loadUnaligned(fromByteOffset: i, as: UInt64.self)
                    if (word & 0x8080_8080_8080_8080) == 0 {
                        i += 8
                    } else {
                        break
                    }
                }
                guard i < count else { break }
                let b0 = base[i]
                if b0 < 0x80 {
                    i += 1
                } else if b0 >= 0xC2 && b0 <= 0xDF {
                    guard i + 1 < count, (base[i + 1] & 0xC0) == 0x80 else {
                        return UTF8Scan(isValid: false, hasSpecialFoldToASCII: false)
                    }
                    let b1 = base[i + 1]
                    if (b0 == 0xC3 && b1 == 0x9F) || (b0 == 0xC4 && (b1 == 0xB0 || b1 == 0xB1))
                        || (b0 == 0xC5 && b1 == 0xBF)
                    {
                        hasSpecial = true
                    }
                    i += 2
                } else if b0 >= 0xE0 && b0 <= 0xEF {
                    guard i + 2 < count else { return UTF8Scan(isValid: false, hasSpecialFoldToASCII: false) }
                    let b1 = base[i + 1]; let b2 = base[i + 2]
                    guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80 else {
                        return UTF8Scan(isValid: false, hasSpecialFoldToASCII: false)
                    }
                    if (b0 == 0xE0 && b1 < 0xA0) || (b0 == 0xED && b1 >= 0xA0) {
                        return UTF8Scan(isValid: false, hasSpecialFoldToASCII: false)
                    }
                    if (b0 == 0xE2 && b1 == 0x84 && b2 == 0xAA) || (b0 == 0xE1 && b1 == 0xBA && b2 == 0x9E) {
                        hasSpecial = true
                    }
                    i += 3
                } else if b0 >= 0xF0 && b0 <= 0xF4 {
                    guard i + 3 < count else { return UTF8Scan(isValid: false, hasSpecialFoldToASCII: false) }
                    let b1 = base[i + 1]; let b2 = base[i + 2]; let b3 = base[i + 3]
                    guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80 else {
                        return UTF8Scan(isValid: false, hasSpecialFoldToASCII: false)
                    }
                    if (b0 == 0xF0 && b1 < 0x90) || (b0 == 0xF4 && b1 >= 0x90) {
                        return UTF8Scan(isValid: false, hasSpecialFoldToASCII: false)
                    }
                    i += 4
                } else {
                    return UTF8Scan(isValid: false, hasSpecialFoldToASCII: false)
                }
            }
            return UTF8Scan(isValid: true, hasSpecialFoldToASCII: hasSpecial)
        }
    }
}
