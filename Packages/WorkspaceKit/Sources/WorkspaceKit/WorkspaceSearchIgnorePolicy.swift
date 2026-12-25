import Foundation
import WorkspaceCore

/// Bounded subset of root and nested `.gitignore` / `.ignore` handling with zero-alloc glob matching.
struct WorkspaceSearchIgnorePolicy: Sendable {
    private let rules: [WorkspaceSearchIgnoreRule]

    static func load(
        rootAuthority: WorkspaceFileSystemRootAuthority,
        candidatePaths: [String],
        limits: WorkspaceSearchLimits,
        reader: any WorkspaceSearchFileReading
    ) async throws -> WorkspaceSearchIgnorePolicy {
        guard limits.maximumIgnoreFiles > 0, limits.maximumIgnoreFileSizeBytes >= 0 else {
            return WorkspaceSearchIgnorePolicy(rules: [])
        }

        let directories = ancestorDirectories(for: candidatePaths)
        let readLimit = limits.maximumIgnoreFileSizeBytes < Int.max
            ? limits.maximumIgnoreFileSizeBytes + 1
            : limits.maximumIgnoreFileSizeBytes
        var reads = 0
        var probes = 0
        var rules: [WorkspaceSearchIgnoreRule] = []

        outer: for directory in directories {
            for filename in [".gitignore", ".ignore"] {
                guard reads < limits.maximumIgnoreFiles,
                      probes < limits.maximumIgnoreFileProbes
                else { break outer }
                try Task.checkCancellation()
                probes += 1

                let relativePath = directory.isEmpty ? filename : "\(directory)/\(filename)"
                guard let location = try? rootAuthority.location(relativePath: relativePath) else {
                    continue
                }

                let data: Data
                do {
                    data = try await reader.readFile(at: location, maximumByteCount: readLimit)
                } catch let error as CancellationError {
                    throw error
                } catch WorkspaceSearchFileReadError.disappeared {
                    continue
                } catch {
                    reads += 1
                    continue
                }
                reads += 1
                guard data.count <= limits.maximumIgnoreFileSizeBytes,
                      let contents = String(data: data, encoding: .utf8)
                else { continue }
                try Task.checkCancellation()
                rules.append(contentsOf: WorkspaceSearchIgnoreRule.parse(contents, baseDirectory: directory))
            }
        }

        return WorkspaceSearchIgnorePolicy(rules: rules)
    }

    func isIgnored(relativePath: String) -> Bool {
        guard !rules.isEmpty else { return false }
        var ignored = false
        for rule in rules where rule.matches(relativePath: relativePath) {
            ignored = !rule.isNegated
        }
        return ignored
    }

    private static func ancestorDirectories(for paths: [String]) -> [String] {
        var directories = [WorkspacePathByteKey(""): ""]
        for path in paths {
            let components = path.splitOnPathSeparator(omittingEmptySubsequences: true)
            guard components.count > 1 else { continue }
            var directory = ""
            for component in components.dropLast() {
                directory = directory.isEmpty ? String(component) : "\(directory)/\(component)"
                directories[WorkspacePathByteKey(directory)] = directory
            }
        }

        return directories.values.sorted { first, second in
            let firstDepth = first.utf8.reduce(into: 0) { if $1 == 0x2F { $0 += 1 } } + (first.isEmpty ? 0 : 1)
            let secondDepth = second.utf8.reduce(into: 0) { if $1 == 0x2F { $0 += 1 } } + (second.isEmpty ? 0 : 1)
            return firstDepth == secondDepth
                ? WorkspacePathByteKey(first) < WorkspacePathByteKey(second)
                : firstDepth < secondDepth
        }
    }
}

private struct WorkspaceSearchIgnoreRule: Sendable {
    let basePrefixUTF8: [UInt8]
    let pattern: String
    let patternComponents: [String]
    let isNegated: Bool
    let isRooted: Bool
    let isDirectoryOnly: Bool
    let hasPathSeparator: Bool

    static func parse(_ contents: String, baseDirectory: String) -> [WorkspaceSearchIgnoreRule] {
        // Strip leading UTF-8 BOM so rule 1 is never corrupted.
        let body = contents.first == "\u{FEFF}" ? contents.dropFirst() : contents[...]
        let basePrefixUTF8 = baseDirectory.isEmpty ? [] : Array("\(baseDirectory)/".utf8)
        return body.split(separator: "\n", omittingEmptySubsequences: false).compactMap { rawLine in
            var line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }

            let isNegated = line.removeFirstIfPresent("!")
            let isRooted = line.removeFirstIfPresent("/")
            let isDirectoryOnly = line.removeLastIfPresent("/")
            guard !line.isEmpty else { return nil }

            let hasPathSeparator = line.containsPathSeparator
            let components = (isRooted || hasPathSeparator)
                ? line.splitOnPathSeparator(omittingEmptySubsequences: false).map(String.init)
                : [line]
            return WorkspaceSearchIgnoreRule(
                basePrefixUTF8: basePrefixUTF8,
                pattern: line,
                patternComponents: components,
                isNegated: isNegated,
                isRooted: isRooted,
                isDirectoryOnly: isDirectoryOnly,
                hasPathSeparator: hasPathSeparator
            )
        }
    }

    func matches(relativePath: String) -> Bool {
        let localPath: Substring
        if basePrefixUTF8.isEmpty {
            localPath = relativePath[...]
        } else {
            guard relativePath.utf8.starts(with: basePrefixUTF8) else { return false }
            let start = relativePath.utf8.index(relativePath.startIndex, offsetBy: basePrefixUTF8.count)
            localPath = relativePath[start...]
        }

        if !isDirectoryOnly, matchesTarget(localPath) {
            return true
        }
        // Only non-negated rules exclude all descendants of a matching directory; `!docs/`
        // must not un-ignore arbitrary files under `docs/` that were excluded by file rules.
        guard !isNegated else { return false }
        return matchesAnyDirectoryPrefix(of: localPath)
    }

    private func matchesAnyDirectoryPrefix(of path: Substring) -> Bool {
        let utf8 = path.utf8
        var index = utf8.startIndex
        while index < utf8.endIndex {
            if utf8[index] == 0x2F {
                let prefix = path[..<index]
                if !prefix.isEmpty, matchesTarget(prefix) {
                    return true
                }
            }
            index = utf8.index(after: index)
        }
        return false
    }

    private func matchesTarget(_ path: Substring) -> Bool {
        if isRooted || hasPathSeparator {
            return WorkspaceSearchGlob.matches(patternComponents: patternComponents, path: path)
        }
        for component in path.splitOnPathSeparator(omittingEmptySubsequences: true) {
            if WorkspaceSearchGlob.matchesComponent(pattern: pattern, value: component) {
                return true
            }
        }
        return false
    }
}

private enum WorkspaceSearchGlob {
    /// Iterative two-pointer backtracking for `**` path globs (zero dictionary/heap allocations).
    static func matches(patternComponents: [String], path: Substring) -> Bool {
        let pathComponents = path.splitOnPathSeparator(omittingEmptySubsequences: false)
        var patIdx = 0
        var pathIdx = 0
        var doubleStarPat: Int?
        var doubleStarPath = 0

        while pathIdx < pathComponents.count {
            if patIdx < patternComponents.count, patternComponents[patIdx] == "**" {
                doubleStarPat = patIdx
                patIdx += 1
                doubleStarPath = pathIdx
            } else if patIdx < patternComponents.count,
                      matchesComponent(pattern: patternComponents[patIdx], value: pathComponents[pathIdx])
            {
                patIdx += 1
                pathIdx += 1
            } else if let star = doubleStarPat {
                doubleStarPath += 1
                pathIdx = doubleStarPath
                patIdx = star + 1
            } else {
                return false
            }
        }
        while patIdx < patternComponents.count, patternComponents[patIdx] == "**" {
            patIdx += 1
        }
        return patIdx == patternComponents.count
    }

    static func matchesComponent(pattern: String, value: Substring) -> Bool {
        let patUTF8 = pattern.utf8
        let valUTF8 = value.utf8
        // Fast pure-ASCII byte matcher (zero allocations).
        if !patUTF8.contains(where: { $0 >= 0x80 }), !valUTF8.contains(where: { $0 >= 0x80 }) {
            return matchesASCII(pattern: patUTF8, value: valUTF8)
        }
        // Unicode-aware wildcard `?` (grapheme) with byte-exact literal matching (NFC != NFD).
        let patChars = Array(pattern)
        let valChars = Array(value)
        var patIdx = 0
        var valIdx = 0
        var starIdx: Int?
        var retryValIdx = 0

        while valIdx < valChars.count {
            if patIdx < patChars.count, patChars[patIdx] == "*" {
                starIdx = patIdx
                patIdx += 1
                retryValIdx = valIdx
            } else if patIdx < patChars.count,
                      patChars[patIdx] == "?"
                      || String(patChars[patIdx]).utf8.elementsEqual(String(valChars[valIdx]).utf8)
            {
                patIdx += 1
                valIdx += 1
            } else if let star = starIdx {
                patIdx = star + 1
                retryValIdx += 1
                valIdx = retryValIdx
            } else {
                return false
            }
        }
        while patIdx < patChars.count, patChars[patIdx] == "*" {
            patIdx += 1
        }
        return patIdx == patChars.count
    }

    private static func matchesASCII(pattern: String.UTF8View, value: Substring.UTF8View) -> Bool {
        var patIdx = pattern.startIndex
        var valIdx = value.startIndex
        var starPat: String.UTF8View.Index?
        var starVal = value.startIndex

        while valIdx < value.endIndex {
            if patIdx < pattern.endIndex, pattern[patIdx] == 0x2A { // '*'
                starPat = patIdx
                patIdx = pattern.index(after: patIdx)
                starVal = valIdx
            } else if patIdx < pattern.endIndex,
                      pattern[patIdx] == 0x3F || pattern[patIdx] == value[valIdx] // '?'
            {
                patIdx = pattern.index(after: patIdx)
                valIdx = value.index(after: valIdx)
            } else if let star = starPat {
                patIdx = pattern.index(after: star)
                starVal = value.index(after: starVal)
                valIdx = starVal
            } else {
                return false
            }
        }
        while patIdx < pattern.endIndex, pattern[patIdx] == 0x2A {
            patIdx = pattern.index(after: patIdx)
        }
        return patIdx == pattern.endIndex
    }
}

private extension String {
    mutating func removeFirstIfPresent(_ character: Character) -> Bool {
        guard first == character else { return false }
        removeFirst()
        return true
    }

    mutating func removeLastIfPresent(_ character: Character) -> Bool {
        guard last == character else { return false }
        removeLast()
        return true
    }
}
