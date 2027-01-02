import Darwin
import Foundation
import MarkdownCore
import os

/// Fast raw UTF-8 validator and needle pre-filter avoiding `String` decoding on non-matching files.
struct RawUTF8Prefilter: Sendable {
    private enum Mode: Sendable { case exact([UInt8]), caseInsensitive([UInt8], hasDigit: Bool), decode }
    private let mode: Mode

    init(query: TextSearchQuery) {
        let utf8 = Array(query.pattern.utf8)
        guard !utf8.isEmpty, !utf8.contains(where: { $0 >= 0x80 }) else {
            mode = .decode
            return
        }
        let sensitive = query.caseSensitivity == .sensitive
            || (query.caseSensitivity == .smart && utf8.contains { $0 >= 0x41 && $0 <= 0x5A })
        mode = sensitive ? .exact(utf8) : .caseInsensitive(
            utf8.map { ($0 >= 0x41 && $0 <= 0x5A) ? ($0 | 0x20) : $0 },
            hasDigit: utf8.contains { $0 >= 0x30 && $0 <= 0x39 }
        )
    }

    func mightMatch(_ data: Data, scan: Scan) -> Bool {
        switch mode {
        case .decode: return true
        case let .exact(needle):
            guard !scan.hasLookAlike, data.count >= needle.count else { return scan.hasLookAlike }
            return data.withUnsafeBytes { hay in
                needle.withUnsafeBytes { tgt in
                    hay.baseAddress
                        .flatMap { hb in tgt.baseAddress.map { Darwin.memmem(hb, hay.count, $0, tgt.count) != nil } } ??
                        false
                }
            }
        case let .caseInsensitive(lower, hasDigit):
            // With a digit in the query, Foundation passes over accents, no-break and zero-width spaces:
            // `5 aout` finds `5 août`.
            let mustDecode = scan.hasLookAlike || (hasDigit && !scan.isASCII)
            guard !mustDecode, data.count >= lower.count else { return mustDecode }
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

    struct Scan {
        /// `hasLookAlike`: some non-ASCII character can match ASCII text (`matchesASCII`).
        var isValid = true, hasLookAlike = false, isASCII = true
    }

    /// Validates RFC 3629 UTF-8 with an 8-byte ASCII fast path.
    static func scanUTF8(_ data: Data) -> Scan {
        data.withUnsafeBytes { raw in
            let count = raw.count
            guard count > 0,
                  let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return Scan() }
            var scan = Scan(), idx = 0
            while idx < count {
                while idx + 8 <= count,
                      (raw.loadUnaligned(fromByteOffset: idx, as: UInt64.self) & 0x8080_8080_8080_8080) == 0
                {
                    idx += 8
                }
                guard idx < count else { break }
                guard let step = consumeScalar(base, at: idx, count: count) else { return Scan(isValid: false) }
                if step.special { scan.hasLookAlike = true }
                if step.len > 1 { scan.isASCII = false }
                idx += step.len
            }
            return scan
        }
    }

    /// Whether Foundation's search can match this non-ASCII character with ASCII text. It does so for the
    /// digits of every script (`２`, `①`, `〇`, `٢`), ligatures, `ß` and a few look-alikes. A file with one
    /// has to be decoded. Numbers that never match may be reported too; that only costs a decode.
    static func matchesASCII(_ scalar: UInt32) -> Bool {
        if scalar < 0x10000 { return basicPlane[Int(scalar)] }
        return !(0x1F300 ... 0x1FAFF).contains(scalar) && scalar < 0x20000 && isNumber(scalar)
    }

    /// Asked for every non-ASCII character of every file, where the property lookup itself is too slow.
    private static let basicPlane: [Bool] = (UInt32(0) ... 0xFFFF).map { scalar in
        switch scalar {
        case 0x3400 ... 0x9FFF: false
        case 0xDF, 0x130, 0x131, 0x17F, 0x37E, 0x1E9E, 0x1FEF, 0x212A, 0xFB00 ... 0xFB06: true
        default: isNumber(scalar)
        }
    }

    private static func isNumber(_ scalar: UInt32) -> Bool {
        Unicode.Scalar(scalar)?.properties.numericType != nil
    }

    private static func consumeScalar(_ base: UnsafePointer<UInt8>, at idx: Int,
                                      count: Int) -> (len: Int, special: Bool)?
    {
        let lead = base[idx]
        if lead < 0x80 { return (1, false) }
        if (0xC2 ... 0xDF).contains(lead), idx + 1 < count, (base[idx + 1] & 0xC0) == 0x80 {
            let b1 = base[idx + 1]
            return (2, matchesASCII(UInt32(lead & 0x1F) << 6 | UInt32(b1 & 0x3F)))
        }
        if (0xE0 ... 0xEF).contains(lead), idx + 2 < count {
            let b1 = base[idx + 1], b2 = base[idx + 2]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, !(lead == 0xE0 && b1 < 0xA0),
                  !(lead == 0xED && b1 >= 0xA0) else { return nil }
            return (3, matchesASCII(UInt32(lead & 0x0F) << 12 | UInt32(b1 & 0x3F) << 6 | UInt32(b2 & 0x3F)))
        }
        if (0xF0 ... 0xF4).contains(lead), idx + 3 < count {
            let b1 = base[idx + 1], b2 = base[idx + 2], b3 = base[idx + 3]
            guard (b1 & 0xC0) == 0x80, (b2 & 0xC0) == 0x80, (b3 & 0xC0) == 0x80,
                  !(lead == 0xF0 && b1 < 0x90), !(lead == 0xF4 && b1 >= 0x90) else { return nil }
            let high = UInt32(lead & 0x07) << 18 | UInt32(b1 & 0x3F) << 12
            return (4, matchesASCII(high | UInt32(b2 & 0x3F) << 6 | UInt32(b3 & 0x3F)))
        }
        return nil
    }
}

/// Read-only runtime parameters shared across every worker in one search run.
struct SearchRunConfig: Sendable {
    let request: WorkspaceSearchRequest
    let reader: any WorkspaceSearchFileReading
    let usesFastRead: Bool
    let prefilter: RawUTF8Prefilter
    let accountingOnly: OSAllocatedUnfairLock<Bool>
    let runInWorker: Bool
    let perFileLimit, fileSizeLimit: Int

    func readAndMatch(_ batch: ArraySlice<(Int, WorkspaceSearchCandidate)>) async throws -> [SearchOutcome] {
        var out: [SearchOutcome] = []
        out.reserveCapacity(batch.count)
        for (idx, cand) in batch {
            try await out.append(readAndMatch(cand, at: idx))
        }
        // Fast reads use the retained root descriptor, which still works after the folder moved away.
        guard usesFastRead, (try? request.rootAuthority.validateCanonicalBinding()) == nil else { return out }
        try Task.checkCancellation()
        return batch.map { idx, cand in
            let bytes = cand.overlay == nil ? 0 : nil
            return .init(index: idx, payload: .skipped(cand.relativePath, .unreadable), diskBytes: bytes)
        }
    }

    private func readAndMatch(_ cand: WorkspaceSearchCandidate, at idx: Int) async throws -> SearchOutcome {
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
            return matchText(overlay.text, target: (path, idx), diskBytes: nil, auth: { auth })
        } catch let err as CancellationError { throw err } catch {
            return .init(index: idx, payload: .skipped(path, Self.skipReason(for: error)), diskBytes: nil)
        }
    }

    private func readDisk(_ path: String, idx: Int) async throws -> SearchOutcome {
        let readLimit = fileSizeLimit < Int.max ? fileSizeLimit + 1 : fileSizeLimit
        do {
            let data: Data, auth: () -> WorkspaceSearchFileAuthority?
            if usesFastRead {
                let res = try WorkspaceSearchDiskFileReader.fastRead(request.rootAuthority, path, maxBytes: readLimit)
                (data, auth) = (res.data, { lazyAuth(path, res.metadata.identity) })
            } else {
                guard let loc = try? request.rootAuthority.location(relativePath: path) else {
                    return .init(index: idx, payload: .skipped(path, .symlinkEscape), diskBytes: nil)
                }
                let res = try await reader.readFileWithAuthority(at: loc, maximumByteCount: readLimit)
                try Task.checkCancellation()
                (data, auth) = (res.data, { res.fileAuthority })
            }
            guard data.count <= fileSizeLimit else {
                return .init(
                    index: idx,
                    payload: .skipped(path, .oversized(byteCount: data.count)),
                    diskBytes: data.count
                )
            }
            let scan = RawUTF8Prefilter.scanUTF8(data)
            return evalDisk(data, scan: scan, target: (path, idx), diskBytes: data.count, auth: auth)
        } catch let err as CancellationError { throw err } catch {
            return .init(index: idx, payload: .skipped(path, Self.skipReason(for: error)), diskBytes: 0)
        }
    }

    private func evalDisk(
        _ data: Data, scan: RawUTF8Prefilter.Scan, target: (path: String, idx: Int),
        diskBytes: Int?, auth: () -> WorkspaceSearchFileAuthority?
    ) -> SearchOutcome {
        guard scan.isValid else { return .init(
            index: target.idx,
            payload: .skipped(target.path, .invalidUTF8),
            diskBytes: diskBytes
        ) }
        if accountingOnly.withLock({ $0 }) { return .init(index: target.idx, payload: .noMatch, diskBytes: diskBytes) }
        if runInWorker, !prefilter.mightMatch(data, scan: scan) {
            return .init(index: target.idx, payload: .noMatch, diskBytes: diskBytes)
        }
        guard let text = String(bytes: data, encoding: .utf8) else {
            return .init(index: target.idx, payload: .skipped(target.path, .invalidUTF8), diskBytes: diskBytes)
        }
        return matchText(text, target: target, diskBytes: diskBytes, auth: auth)
    }

    private func matchText(
        _ text: String, target: (path: String, idx: Int),
        diskBytes: Int?, auth: () -> WorkspaceSearchFileAuthority?
    ) -> SearchOutcome {
        guard runInWorker else {
            return .init(index: target.idx, payload: .deferred(text, target.path, auth()), diskBytes: diskBytes)
        }
        if accountingOnly.withLock({ $0 }) { return .init(index: target.idx, payload: .noMatch, diskBytes: diskBytes) }
        let hits = TextSearchEngine.matches(in: text, query: request.query, limit: perFileLimit)
        // Of the text, not of the file's bytes: opening a result compares it with text that has no byte order mark.
        let fp = hits.isEmpty ? nil : WorkspaceSearchContentFingerprint(text: text)
        let resolvedAuth = (diskBytes == nil || !hits.isEmpty) ? auth() : nil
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
        let missing = (ns.domain == NSCocoaErrorDomain
            && (ns.code == NSFileNoSuchFileError || ns.code == NSFileReadNoSuchFileError))
            || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT))
        return missing ? .disappeared : .unreadable
    }
}
