#if DEBUG
    import Foundation

    /// Deterministic, app-container-owned fixture for out-of-process workspace-search UI tests.
    ///
    /// The fixture only creates files. Opening and searching continue through production
    /// `AppState`, `WorkspaceKit`, retained-authority, and editor-navigation paths.
    enum DebugWorkspaceSearchFixture {
        static let environmentKey = "PLAINSONG_DEBUG_WORKSPACE_SEARCH_FIXTURE"
        static let identifierPrefix = "ws4a-"
        static let staleFixtureAge: TimeInterval = 60 * 60
        static let userDefaultsSuiteName = "app.plainsong.editor.DebugWorkspaceSearchFixture"

        enum FixtureError: Error { case invalidIdentifier }

        @MainActor
        static func makeIsolatedAppState() -> AppState {
            let defaults = UserDefaults(suiteName: userDefaultsSuiteName)!
            clearIsolatedDefaults(defaults)
            return AppState(
                lastOpenedFileStore: DebugLastOpenedFileStore(),
                recentItemStore: DebugRecentItemStore(),
                workspaceMutationOperationRecoveryStore: TransientMutationOperationStore(),
                workspaceMutationTextRecoveryStore: TransientMutationTextStore(),
                shouldRestoreLastOpenedFile: false,
                userDefaults: defaults
            )
        }

        static func clearIsolatedDefaults(
            _ userDefaults: UserDefaults? = UserDefaults(suiteName: userDefaultsSuiteName)
        ) {
            userDefaults?.removePersistentDomain(forName: userDefaultsSuiteName)
        }

        static func create(
            identifier: String, fileManager: FileManager = .default, now: Date = Date()
        ) throws -> URL {
            let safe = identifier.unicodeScalars.filter {
                CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
            }.prefix(64)
            guard !safe.isEmpty else { throw FixtureError.invalidIdentifier }
            let safeID = String(String.UnicodeScalarView(Array(safe)))
            let root = fileManager.temporaryDirectory.appendingPathComponent("PlainsongUITests", isDirectory: true)
            try removeStaleFixtures(in: root, excluding: safeID, fileManager: fileManager, now: now)
            let workspaceURL = root.appendingPathComponent(safeID, isDirectory: true)
            let postsURL = workspaceURL.appendingPathComponent("posts", isDirectory: true)
            if fileManager.fileExists(atPath: workspaceURL.path) { try fileManager.removeItem(at: workspaceURL) }
            try fileManager.createDirectory(at: postsURL, withIntermediateDirectories: true)
            try Data("前言\n搜尋 alpha\n".utf8)
                .write(to: workspaceURL.appendingPathComponent("a-overview.md"), options: .atomic)
            try Data("# 😀前言\n測試 搜尋 目標\n".utf8)
                .write(to: postsURL.appendingPathComponent("b-target.mdx"), options: .atomic)
            try Data("最後一篇：搜尋\n".utf8)
                .write(to: workspaceURL.appendingPathComponent("z-last.md"), options: .atomic)
            return workspaceURL
        }

        static func removeStaleFixtures(
            in fixturesRoot: URL, excluding currentIdentifier: String,
            fileManager: FileManager = .default, now: Date = Date()
        ) throws {
            guard fileManager.fileExists(atPath: fixturesRoot.path) else { return }
            removeStaleEntries(
                in: fixturesRoot, prefix: identifierPrefix, excluding: currentIdentifier,
                staleAge: staleFixtureAge, fileManager: fileManager, now: now
            )
        }
    }

    // swiftlint:disable:next function_parameter_count
    private func removeStaleEntries(
        in root: URL, prefix: String, excluding currentID: String,
        staleAge: TimeInterval, fileManager: FileManager, now: Date
    ) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard let entries = try? fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return }
        for entry in entries where entry.lastPathComponent != currentID && entry.lastPathComponent.hasPrefix(prefix) {
            guard let values = try? entry.resourceValues(forKeys: Set(keys)),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) >= staleAge
            else { continue }
            try? fileManager.removeItem(at: entry)
        }
    }

    final class DebugLastOpenedFileStore: LastOpenedFilePersisting {
        func save(_: URL) {}
        func restore() -> URL? {
            nil
        }
    }

    final class DebugRecentItemStore: RecentItemPersisting {
        func save(_: URL) {}
        func restore() -> [URL] {
            []
        }
    }
#endif
