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
                } catch {
                    reads += 1
                    continue
                }
                reads += 1
                guard data.count <= limits.maximumIgnoreFileSizeBytes,
                      let body = String(data: data, encoding: .utf8) else { continue }
                try Task.checkCancellation()
                rules.append(contentsOf: WorkspaceSearchIgnoreRule.parse(body, baseDir: dir))
            }
        }
        return .init(rules: rules)
    }

    /// Decides each folder of the path from the root down, then the file. A level that no rule matches
    /// keeps the answer of its folder. Unlike in Git, a later `!` rule may re-include a child of an ignored folder.
    func isIgnored(relativePath: String) -> Bool {
        let path = relativePath.splitOnPathSeparator(omittingEmptySubsequences: true)
        var excludingRule = -1
        for index in path.indices {
            let isDirectory = index < path.count - 1
            guard let rule = rules.lastIndex(where: { $0.matches(path[...index], isDirectory: isDirectory) }),
                  rule > excludingRule else { continue }
            excludingRule = rules[rule].isNegated ? -1 : rule
        }
        return excludingRule >= 0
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
    let base: [Substring]
    let components: [String]
    let isNegated, isDirOnly: Bool

    static func parse(_ contents: String, baseDir: String) -> [Self] {
        let body = contents.first == "\u{FEFF}" ? contents.dropFirst() : contents[...]
        let base = baseDir.splitOnPathSeparator()
        // `\r\n` is one `Character`, which a split at `\n` passes over.
        return body.split { $0 == "\n" || $0 == "\r\n" }.compactMap { rawLine in
            // As in Git, only trailing spaces are not part of a name.
            var line = String(rawLine)
            while line.last == " " || line.last == "\r" {
                line.removeLast()
            }
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            let neg = line.first == "!" ? (line.removeFirst(), true).1 : false
            let rooted = line.first == "/" ? (line.removeFirst(), true).1 : false
            let dirOnly = line.last == "/" ? (line.removeLast(), true).1 : false
            guard !line.isEmpty else { return nil }
            // A pattern without a separator names an entry at any depth.
            let anyDepth = rooted || line.containsPathSeparator ? [] : ["**"]
            let comps = line.splitOnPathSeparator(omittingEmptySubsequences: false).map(String.init)
            // `dir/**` names everything inside `dir`, but not `dir`.
            let inside = comps.count > 1 && comps.last == "**" ? ["*"] : []
            return Self(base: base, components: anyDepth + comps + inside, isNegated: neg, isDirOnly: dirOnly)
        }
    }

    /// Whether this rule names the entry at `path` itself, not something above it.
    func matches(_ path: ArraySlice<Substring>, isDirectory: Bool) -> Bool {
        guard isDirectory || !isDirOnly, path.count > base.count,
              zip(base, path).allSatisfy({ $0.utf8.elementsEqual($1.utf8) }) else { return false }
        return Self.matchWildcard(components, path.dropFirst(base.count), star: "**") { Self.matchComp($0, $1) }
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
