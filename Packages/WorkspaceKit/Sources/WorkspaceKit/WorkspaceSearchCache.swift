import Darwin
import Foundation
import MarkdownCore
import os

/// Bounded per-service cache for plans and raw UTF-8 bytes keyed by `(rootAuthority, workspaceGeneration)`.
final class WorkspaceSearchCache: Sendable {
    private static let maxSlabBytes = 32 * 1024 * 1024

    struct PlanKey: Equatable {
        let identity: WorkspaceFileSystemIdentity
        let rootPath: WorkspacePathByteKey
        let generation: UInt64
        let entryCount, snapshotHash: Int
        let limits: WorkspaceSearchLimits
    }

    struct CachedFile {
        let data: Data
        let identity: WorkspaceFileSystemIdentity
        let scan: (valid: Bool, special: Bool)
    }

    private struct State {
        var key: PlanKey?
        var basePlan: WorkspaceSearchCandidatePlan?
        var files: [WorkspacePathByteKey: CachedFile] = [:]
        var slabBytes = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    static func makeKey(for req: WorkspaceSearchRequest) -> PlanKey {
        var hasher = Hasher()
        hasher.combine(req.snapshot.entries.count)
        for entry in req.snapshot.entries {
            hasher.combine(entry.relativePath)
            hasher.combine(entry.identity)
        }
        return PlanKey(
            identity: req.rootAuthority.physicalIdentity,
            rootPath: WorkspacePathByteKey(req.rootAuthority.canonicalRootURL.path(percentEncoded: false)),
            generation: req.workspaceGeneration, entryCount: req.snapshot.entries.count,
            snapshotHash: hasher.finalize(), limits: req.limits
        )
    }

    func lookupPlan(_ key: PlanKey) -> WorkspaceSearchCandidatePlan? {
        state.withLock { $0.key == key ? $0.basePlan : nil }
    }

    func storePlan(_ plan: WorkspaceSearchCandidatePlan, for key: PlanKey) {
        state.withLock {
            if $0.key != key { ($0.key, $0.slabBytes) = (key, 0); $0.files.removeAll(keepingCapacity: true) }
            $0.basePlan = plan
        }
    }

    func lookupFile(_ pathKey: WorkspacePathByteKey, for key: PlanKey) -> CachedFile? {
        state.withLock { $0.key == key ? $0.files[pathKey] : nil }
    }

    func storeFile(_ entry: CachedFile, pathKey: WorkspacePathByteKey, for key: PlanKey) {
        state.withLock {
            guard $0.key == key, $0.files[pathKey] == nil,
                  $0.slabBytes + entry.data.count <= Self.maxSlabBytes else { return }
            $0.files[pathKey] = entry
            $0.slabBytes += entry.data.count
        }
    }
}

/// Fast raw UTF-8 validator and needle pre-filter avoiding `String` decoding on non-matching files.
struct RawUTF8Prefilter: Sendable {
    private enum Mode: Sendable { case exact([UInt8]), caseInsensitive([UInt8]), decode }
    private let mode: Mode

    init(query: TextSearchQuery) {
        let utf8 = Array(query.pattern.utf8)
        guard !utf8.isEmpty, !utf8.contains(where: { $0 >= 0x80 }) else { mode = .decode; return }
        let sensitive = query.caseSensitivity == .sensitive
            || (query.caseSensitivity == .smart && utf8.contains { $0 >= 0x41 && $0 <= 0x5A })
        mode = sensitive ? .exact(utf8) : .caseInsensitive(utf8.map { ($0 >= 0x41 && $0 <= 0x5A) ? ($0 | 0x20) : $0 })
    }

    func mightMatch(_ data: Data, specialFold: Bool) -> Bool {
        switch mode {
        case .decode: return true
        case let .exact(needle):
            guard data.count >= needle.count else { return false }
            return data.withUnsafeBytes { hay in
                needle.withUnsafeBytes { tgt in
                    hay.baseAddress
                        .flatMap { hb in tgt.baseAddress.map { Darwin.memmem(hb, hay.count, $0, tgt.count) != nil } } ??
                        false
                }
            }
        case let .caseInsensitive(lower):
            guard !specialFold, data.count >= lower.count else { return specialFold }
            let lo = lower[0], hi = (lo >= 0x61 && lo <= 0x7A) ? (lo & ~0x20) : lo
            return data.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                outer: for idx in 0 ... (bytes.count - lower.count) where bytes[idx] == lo || bytes[idx] == hi {
                    for off in 1 ..< lower.count {
                        var ch = bytes[idx + off]
                        if ch >= 0x41, ch <= 0x5A { ch |= 0x20 }
                        if ch != lower[off] { continue outer }
                    }
                    return true
                }
                return false
            }
        }
    }

    /// Validates RFC 3629 UTF-8 with an 8-byte ASCII fast path and detects ASCII-folding Unicode scalars.
    static func scanUTF8(_ data: Data) -> (valid: Bool, special: Bool) {
        data.withUnsafeBytes { raw in
            let count = raw.count
            guard count > 0,
                  let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return (true, false) }
            var special = false, idx = 0
            while idx < count {
                while idx + 8 <= count,
                      (raw.loadUnaligned(fromByteOffset: idx, as: UInt64.self) & 0x8080_8080_8080_8080) == 0
                {
                    idx += 8
                }
                guard idx < count else { break }
                guard let step = consumeScalar(base, at: idx, count: count) else { return (false, false) }
                special = special || step.special
                idx += step.len
            }
            return (true, special)
        }
    }

    private static func consumeScalar(_ base: UnsafePointer<UInt8>, at idx: Int,
                                      count: Int) -> (len: Int, special: Bool)?
    {
        let lead = base[idx]
        if lead < 0x80 { return (1, false) }
        if (0xC2 ... 0xDF).contains(lead), idx + 1 < count, (base[idx + 1] & 0xC0) == 0x80 {
            let b1 = base[idx + 1]
            let special = (lead == 0xC3 && b1 == 0x9F) || (lead == 0xC4 && (b1 == 0xB0 || b1 == 0xB1)) ||
                (lead == 0xC5 && b1 == 0xBF)
            return (2, special)
        }
        if (0xE0 ... 0xEF).contains(lead), idx + 2 < count {
            let b1 = base[idx + 1], b2 = base[idx + 2]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, !(lead == 0xE0 && b1 < 0xA0),
                  !(lead == 0xED && b1 >= 0xA0) else { return nil }
            return (3, (lead == 0xE2 && b1 == 0x84 && b2 == 0xAA) || (lead == 0xE1 && b1 == 0xBA && b2 == 0x9E))
        }
        if (0xF0 ... 0xF4).contains(lead), idx + 3 < count {
            let b1 = base[idx + 1], b2 = base[idx + 2], b3 = base[idx + 3]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80,
                  !(lead == 0xF0 && b1 < 0x90), !(lead == 0xF4 && b1 >= 0x90) else { return nil }
            return (4, false)
        }
        return nil
    }
}

/// Read-only runtime parameters shared across every worker in one search run.
struct SearchRunConfig: Sendable {
    let request: WorkspaceSearchRequest
    let reader: any WorkspaceSearchFileReading
    let cache: WorkspaceSearchCache?
    let planKey: WorkspaceSearchCache.PlanKey?
    let prefilter: RawUTF8Prefilter
    let accountingOnly: OSAllocatedUnfairLock<Bool>
    let runInWorker: Bool
    let perFileLimit, fileSizeLimit: Int

    func readAndMatch(_ cand: WorkspaceSearchCandidate, at idx: Int) async throws -> SearchOutcome {
        try Task.checkCancellation()
        let path = cand.relativePath
        guard WorkspaceSearchCandidatePlanner.hasMarkdownExtension(path) else {
            return .init(index: idx, payload: .skipped(path, .unsupportedPhysicalFileKind), diskBytes: nil)
        }
        if let overlay = cand.overlay {
            return try await readOverlay(path, overlay: overlay, idx: idx)
        } else {
            return try await readDisk(path, idx: idx)
        }
    }

    private func readOverlay(_ path: String, overlay: WorkspaceSearchOverlay, idx: Int) async throws -> SearchOutcome {
        guard let loc = try? request.rootAuthority.location(relativePath: path) else {
            return .init(index: idx, payload: .skipped(path, .symlinkEscape), diskBytes: nil)
        }
        do {
            let auth = try await reader.validateFileAuthority(at: loc)
            try Task.checkCancellation()
            let bytes = overlay.text.utf8.count
            guard bytes <= fileSizeLimit else {
                return .init(index: idx, payload: .skipped(path, .oversized(byteCount: bytes)), diskBytes: nil)
            }
            return matchText(overlay.text, data: nil, target: (path, idx), diskBytes: nil, auth: { auth })
        } catch let err as CancellationError { throw err } catch {
            return .init(index: idx, payload: .skipped(path, Self.skipReason(for: error)), diskBytes: nil)
        }
    }

    private func readDisk(_ path: String, idx: Int) async throws -> SearchOutcome {
        let key = WorkspacePathByteKey(path)
        if let cache, let planKey, let hit = cache.lookupFile(key, for: planKey) {
            return evalDisk(hit.data, scan: hit.scan, target: (path, idx), diskBytes: nil) {
                lazyAuth(path, hit.identity)
            }
        }
        let loc = cache == nil ? try? request.rootAuthority.location(relativePath: path) : nil
        if cache == nil,
           loc == nil { return .init(index: idx, payload: .skipped(path, .symlinkEscape), diskBytes: nil) }
        let readLimit = fileSizeLimit < Int.max ? fileSizeLimit + 1 : fileSizeLimit
        do {
            let data: Data, auth: () -> WorkspaceSearchFileAuthority?, cachedID: WorkspaceFileSystemIdentity?
            if let loc {
                let res = try await reader.readFileWithAuthority(at: loc, maximumByteCount: readLimit)
                try Task.checkCancellation()
                (data, auth, cachedID) = (res.data, { res.fileAuthority }, nil)
            } else {
                let res = try WorkspaceSearchDiskFileReader.fastRead(request.rootAuthority, path, maxBytes: readLimit)
                let id = res.metadata.identity
                (data, auth, cachedID) = (res.data, { lazyAuth(path, id) }, id)
            }
            guard data.count <= fileSizeLimit else {
                return .init(
                    index: idx,
                    payload: .skipped(path, .oversized(byteCount: data.count)),
                    diskBytes: data.count
                )
            }
            let scan = RawUTF8Prefilter.scanUTF8(data)
            if let cache, let planKey, let cachedID {
                cache.storeFile(.init(data: data, identity: cachedID, scan: scan), pathKey: key, for: planKey)
            }
            return evalDisk(data, scan: scan, target: (path, idx), diskBytes: data.count, auth: auth)
        } catch let err as CancellationError { throw err } catch {
            return .init(index: idx, payload: .skipped(path, Self.skipReason(for: error)), diskBytes: 0)
        }
    }

    private func evalDisk(
        _ data: Data, scan: (valid: Bool, special: Bool), target: (path: String, idx: Int),
        diskBytes: Int?, auth: () -> WorkspaceSearchFileAuthority?
    ) -> SearchOutcome {
        guard scan.valid else { return .init(
            index: target.idx,
            payload: .skipped(target.path, .invalidUTF8),
            diskBytes: diskBytes
        ) }
        if accountingOnly.withLock({ $0 }) { return .init(index: target.idx, payload: .noMatch, diskBytes: diskBytes) }
        if runInWorker, !prefilter.mightMatch(data, specialFold: scan.special) {
            return .init(index: target.idx, payload: .noMatch, diskBytes: diskBytes)
        }
        guard let text = String(bytes: data, encoding: .utf8) else {
            return .init(index: target.idx, payload: .skipped(target.path, .invalidUTF8), diskBytes: diskBytes)
        }
        return matchText(text, data: data, target: target, diskBytes: diskBytes, auth: auth)
    }

    private func matchText(
        _ text: String, data: Data?, target: (path: String, idx: Int),
        diskBytes: Int?, auth: () -> WorkspaceSearchFileAuthority?
    ) -> SearchOutcome {
        guard runInWorker else {
            return .init(index: target.idx, payload: .deferred(text, target.path, auth()), diskBytes: diskBytes)
        }
        if accountingOnly.withLock({ $0 }) { return .init(index: target.idx, payload: .noMatch, diskBytes: diskBytes) }
        let hits = TextSearchEngine.matches(in: text, query: request.query, limit: perFileLimit)
        let fp = hits.isEmpty ? nil : (data.map(WorkspaceSearchContentFingerprint.init(utf8Data:)) ?? .init(text: text))
        let resolvedAuth = (data == nil || !hits.isEmpty) ? auth() : nil
        return .init(index: target.idx, payload: .matched(target.path, hits, fp, resolvedAuth), diskBytes: diskBytes)
    }

    private func lazyAuth(_ path: String, _ id: WorkspaceFileSystemIdentity) -> WorkspaceSearchFileAuthority? {
        (try? request.rootAuthority.location(relativePath: path)).map { .init(location: $0, identity: id) }
    }

    private static func skipReason(for error: Error) -> WorkspaceSearchSkipReason {
        if let readErr = error as? WorkspaceSearchFileReadError {
            return switch readErr {
            case .disappeared: .disappeared
            case .unreadable: .unreadable
            case .symbolicLink: .symlinkEscape
            case .notRegularFile: .unsupportedPhysicalFileKind
            }
        }
        let ns = error as NSError
        let missing = (ns
            .domain == NSCocoaErrorDomain && (ns.code == NSFileNoSuchFileError || ns.code == NSFileReadNoSuchFileError))
            || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT))
        return missing ? .disappeared : .unreadable
    }
}
