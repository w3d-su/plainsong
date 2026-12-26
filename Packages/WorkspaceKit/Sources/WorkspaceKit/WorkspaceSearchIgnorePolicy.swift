import Foundation
import WorkspaceCore

/// Bounded subset of root and nested `.gitignore` / `.ignore` handling with zero-alloc glob matching.
struct WorkspaceSearchIgnorePolicy: Sendable {
    private let rules: [WorkspaceSearchIgnoreRule]

    static func load(
        rootAuthority: WorkspaceFileSystemRootAuthority, candidatePaths: [String],
        limits: WorkspaceSearchLimits, reader: any WorkspaceSearchFileReading
    ) async throws -> WorkspaceSearchIgnorePolicy {
        guard limits.maximumIgnoreFiles > 0, limits.maximumIgnoreFileSizeBytes >= 0 else { return .init(rules: []) }
        let cap = limits.maximumIgnoreFileSizeBytes < Int.max
            ? limits.maximumIgnoreFileSizeBytes + 1 : limits.maximumIgnoreFileSizeBytes
        var reads = 0, probes = 0, rules: [WorkspaceSearchIgnoreRule] = []
        outer: for dir in ancestorDirs(for: candidatePaths) {
            for name in [".gitignore", ".ignore"] {
                guard reads < limits.maximumIgnoreFiles, probes < limits.maximumIgnoreFileProbes else { break outer }
                try Task.checkCancellation()
                probes += 1
                guard let loc = try? rootAuthority.location(relativePath: dir.isEmpty ? name : "\(dir)/\(name)")
                else { continue }
                let data: Data
                do {
                    data = try await reader.readFile(at: loc, maximumByteCount: cap)
                } catch let err as CancellationError { throw err } catch WorkspaceSearchFileReadError.disappeared {
                    continue
                } catch { reads += 1; continue }
                reads += 1
                guard data.count <= limits.maximumIgnoreFileSizeBytes,
                      let body = String(data: data, encoding: .utf8) else { continue }
                try Task.checkCancellation()
                rules.append(contentsOf: WorkspaceSearchIgnoreRule.parse(body, baseDir: dir))
            }
        }
        return .init(rules: rules)
    }

    func isIgnored(relativePath: String) -> Bool {
        var ignored = false
        for rule in rules where rule.matches(relativePath) {
            ignored = !rule.isNegated
        }
        return ignored
    }

    private static func ancestorDirs(for paths: [String]) -> [String] {
        var dirs = [WorkspacePathByteKey(""): ""]
        for path in paths {
            let parts = path.splitOnPathSeparator(omittingEmptySubsequences: true)
            guard parts.count > 1 else { continue }
            var dir = ""
            for part in parts.dropLast() {
                dir = dir.isEmpty ? String(part) : "\(dir)/\(part)"
                dirs[WorkspacePathByteKey(dir)] = dir
            }
        }
        return dirs.values.sorted { lhs, rhs in
            let ld = lhs.isEmpty ? 0 : lhs.utf8.reduce(1) { $0 + ($1 == 0x2F ? 1 : 0) }
            let rd = rhs.isEmpty ? 0 : rhs.utf8.reduce(1) { $0 + ($1 == 0x2F ? 1 : 0) }
            return ld == rd ? WorkspacePathByteKey(lhs) < WorkspacePathByteKey(rhs) : ld < rd
        }
    }
}

private struct WorkspaceSearchIgnoreRule: Sendable {
    let basePrefixUTF8: [UInt8]
    let pattern: String
    let components: [String]
    let isNegated, isDirOnly, matchPath: Bool

    static func parse(_ contents: String, baseDir: String) -> [Self] {
        let body = contents.first == "\u{FEFF}" ? contents.dropFirst() : contents[...]
        let prefix = baseDir.isEmpty ? [] : Array("\(baseDir)/".utf8)
        return body.split(separator: "\n", omittingEmptySubsequences: false).compactMap { rawLine in
            var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            let neg = line.first == "!" ? (line.removeFirst(), true).1 : false
            let rooted = line.first == "/" ? (line.removeFirst(), true).1 : false
            let dirOnly = line.last == "/" ? (line.removeLast(), true).1 : false
            guard !line.isEmpty else { return nil }
            let matchPath = rooted || line.containsPathSeparator
            let comps = matchPath ? line.splitOnPathSeparator(omittingEmptySubsequences: false).map(String.init) : []
            return Self(
                basePrefixUTF8: prefix,
                pattern: line,
                components: comps,
                isNegated: neg,
                isDirOnly: dirOnly,
                matchPath: matchPath
            )
        }
    }

    func matches(_ path: String) -> Bool {
        let local: Substring
        if basePrefixUTF8.isEmpty {
            local = path[...]
        } else {
            guard path.utf8.starts(with: basePrefixUTF8) else { return false }
            local = path[path.utf8.index(path.startIndex, offsetBy: basePrefixUTF8.count)...]
        }
        if !isDirOnly, matchesTarget(local) { return true }
        guard !isNegated else { return false }
        var idx = local.utf8.startIndex
        while idx < local.utf8.endIndex {
            if local.utf8[idx] == 0x2F, idx > local.utf8.startIndex, matchesTarget(local[..<idx]) { return true }
            idx = local.utf8.index(after: idx)
        }
        return false
    }

    private func matchesTarget(_ path: Substring) -> Bool {
        if matchPath {
            return Self.matchWildcard(
                components,
                path.splitOnPathSeparator(omittingEmptySubsequences: false),
                star: "**"
            ) {
                Self.matchComp($0, $1)
            }
        }
        return path.splitOnPathSeparator(omittingEmptySubsequences: true).contains { Self.matchComp(pattern, $0) }
    }

    private static func matchComp(_ pat: String, _ val: Substring) -> Bool {
        let pu = pat.utf8, vu = val.utf8
        if !pu.contains(where: { $0 >= 0x80 }), !vu.contains(where: { $0 >= 0x80 }) {
            return matchWildcard(pu, vu, star: 0x2A) { $0 == 0x3F || $0 == $1 }
        }
        return matchWildcard(Array(pat), Array(val), star: "*") {
            $0 == "?" || String($0).utf8.elementsEqual(String($1).utf8)
        }
    }

    private static func matchWildcard<P: Collection, V: Collection>(
        _ pat: P, _ val: V, star: P.Element, matches: (P.Element, V.Element) -> Bool
    ) -> Bool where P.Element: Equatable {
        var pi = pat.startIndex, vi = val.startIndex, sv = val.startIndex
        var sp: P.Index?
        while vi < val.endIndex {
            if pi < pat.endIndex, pat[pi] == star {
                (sp, pi, sv) = (pi, pat.index(after: pi), vi)
            } else if pi < pat.endIndex, matches(pat[pi], val[vi]) {
                (pi, vi) = (pat.index(after: pi), val.index(after: vi))
            } else if let saved = sp {
                sv = val.index(after: sv)
                (pi, vi) = (pat.index(after: saved), sv)
            } else {
                return false
            }
        }
        while pi < pat.endIndex, pat[pi] == star {
            pi = pat.index(after: pi)
        }
        return pi == pat.endIndex
    }
}
