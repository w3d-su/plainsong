#if DEBUG
    import Darwin
    import Foundation

    /// Deterministic, app-container-owned fixture for out-of-process editor-find UI tests.
    ///
    /// The fixture creates isolated source plus private ownership metadata only. Opening,
    /// matching, navigation, focus, and accessibility continue through the launched app's
    /// production paths.
    enum DebugEditorFindFixture {
        static let environmentKey = "PLAINSONG_DEBUG_EDITOR_FIND_FIXTURE"
        static let cleanupTokenEnvironmentKey = "PLAINSONG_DEBUG_EDITOR_FIND_CLEANUP_TOKEN"
        static let cleanupReceiptPasteboardType = "app.plainsong.editor.debug.editor-find-cleanup"
        static let cleanupRequestPasteboardType = "app.plainsong.editor.debug.editor-find-cleanup-request"
        static let identifierPrefix = "f9-"
        static let staleFixtureAge: TimeInterval = 60 * 60

        enum FixtureError: Error, Equatable {
            case invalidIdentifier, fixtureAlreadyExists, unsafeFixturesRoot
            case unsafeCreatedFixture, fixtureRemovalDidNotComplete
        }

        final class CreatedFixture {
            let identifier: String
            let workspaceURL: URL
            private let fixturesRoot: URL
            private var isVerifiedRemoved = false

            init(identifier: String, workspaceURL: URL, fixturesRoot: URL) {
                self.identifier = identifier
                self.workspaceURL = workspaceURL
                self.fixturesRoot = fixturesRoot
            }

            /// Removes only the fixture represented by this app-created handle.
            ///
            /// The UI test never supplies a path to this operation. Revalidating the root,
            /// direct-child relationship, and entry type keeps a compromised or stale handle
            /// from widening deletion authority.
            func remove(fileManager: FileManager = .default) throws {
                if isVerifiedRemoved { return }
                let root = fixturesRoot.standardizedFileURL
                let workspace = workspaceURL.standardizedFileURL
                guard identifier.hasPrefix(DebugEditorFindFixture.identifierPrefix),
                      identifier == workspace.lastPathComponent,
                      workspace.deletingLastPathComponent() == root,
                      !isSymbolicLink(at: root), !isSymbolicLink(at: workspace)
                else { throw FixtureError.unsafeCreatedFixture }
                if fileManager.fileExists(atPath: workspace.path) { try fileManager.removeItem(at: workspace) }
                var status = stat()
                guard workspace.path.withCString({ Darwin.lstat($0, &status) != 0 }) else {
                    throw FixtureError.fixtureRemovalDidNotComplete
                }
                isVerifiedRemoved = true
            }
        }

        static func create(
            identifier: String,
            fileManager: FileManager = .default,
            now: Date = Date(),
            fixturesRootOverride: URL? = nil
        ) throws -> CreatedFixture {
            let validID = try validatedIdentifier(identifier)
            let root = (
                fixturesRootOverride
                    ?? fileManager.temporaryDirectory
                    .appendingPathComponent("PlainsongEditorFindUITests", isDirectory: true)
            ).standardizedFileURL
            try ensureSafeFixturesRoot(root, fileManager: fileManager)
            removeStaleEntries(
                in: root, prefix: identifierPrefix, excluding: validID,
                staleAge: staleFixtureAge, fileManager: fileManager, now: now
            )
            let workspaceURL = root.appendingPathComponent(validID, isDirectory: true)
            var status = stat()
            if workspaceURL.path.withCString({ Darwin.lstat($0, &status) == 0 }) {
                throw FixtureError.fixtureAlreadyExists
            }
            try fileManager.createDirectory(at: workspaceURL, withIntermediateDirectories: false)
            do {
                let source = "needle one\nneedle two\nneedle three\ncaseprobe\nCASEPROBE\n"
                    + "wordprobe\nwordprobeTail\nheadwordprobe\n" + String(repeating: "x ", count: 10001)
                try Data(source.utf8).write(to: workspaceURL.appendingPathComponent("editor-find.md"), options: .atomic)
            } catch {
                try? fileManager.removeItem(at: workspaceURL)
                throw error
            }
            return CreatedFixture(identifier: validID, workspaceURL: workspaceURL, fixturesRoot: root)
        }

        static func validatedIdentifier(_ identifier: String) throws -> String {
            let safe = identifier.unicodeScalars.filter {
                CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
            }
            guard !safe.isEmpty, safe.count <= 64,
                  String(String.UnicodeScalarView(safe)) == identifier,
                  identifier.hasPrefix(identifierPrefix)
            else { throw FixtureError.invalidIdentifier }
            return identifier
        }

        static func cleanupReceipt(identifier: String, token: String) -> String {
            "removed:\(identifier):\(token)"
        }

        static func cleanupRequest(identifier: String, token: String) -> String {
            "quit:\(identifier):\(token)"
        }

        static func cleanupPasteboardName(token: String) -> String {
            "app.plainsong.editor.debug.editor-find-cleanup.\(token)"
        }

        static func cleanupRequestMatches(fixtureIdentifier: String, cleanupToken: String, request: String) -> Bool {
            !cleanupToken.isEmpty && request == cleanupRequest(identifier: fixtureIdentifier, token: cleanupToken)
        }

        private static func ensureSafeFixturesRoot(_ root: URL, fileManager: FileManager) throws {
            var status = stat()
            if root.path.withCString({ Darwin.lstat($0, &status) == 0 }) {
                guard (status.st_mode & S_IFMT) == mode_t(S_IFDIR) else { throw FixtureError.unsafeFixturesRoot }
                return
            }
            try fileManager.createDirectory(
                at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        }

        private static func isSymbolicLink(at url: URL) -> Bool {
            var status = stat()
            guard url.path.withCString({ Darwin.lstat($0, &status) == 0 }) else { return false }
            return (status.st_mode & S_IFMT) == mode_t(S_IFLNK)
        }
    }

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
