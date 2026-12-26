#if DEBUG
    import Darwin
    import Foundation

    /// Deterministic, app-container-owned fixture for out-of-process editor-find UI tests.
    ///
    /// Creates an isolated directory under `temporaryDirectory/PlainsongEditorFindUITests/<id>`
    /// containing `editor-find.md`, validates `f9-*` identifier boundaries with no-follow checks,
    /// cleans up stale fixtures, and verifies removal on graceful quit.
    enum DebugEditorFindFixture {
        static let environmentKey = "PLAINSONG_DEBUG_EDITOR_FIND_FIXTURE"
        static let cleanupTokenEnvironmentKey = "PLAINSONG_DEBUG_EDITOR_FIND_CLEANUP_TOKEN"
        static let cleanupReceiptPasteboardType = "app.plainsong.editor.debug.editor-find-cleanup"
        static let cleanupRequestPasteboardType = "app.plainsong.editor.debug.editor-find-cleanup-request"
        static let identifierPrefix = "f9-"
        static let staleFixtureAge: TimeInterval = 60 * 60

        enum FixtureError: Error, Equatable {
            case invalidIdentifier
            case fixtureAlreadyExists
            case unsafeFixturesRoot
            case unsafeCreatedFixture
            case fixtureRemovalDidNotComplete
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

            func remove(fileManager: FileManager = .default) throws {
                if isVerifiedRemoved { return }
                let normalizedRoot = fixturesRoot.standardizedFileURL
                let normalizedWorkspace = workspaceURL.standardizedFileURL
                guard identifier.hasPrefix(DebugEditorFindFixture.identifierPrefix),
                      identifier == normalizedWorkspace.lastPathComponent,
                      normalizedWorkspace.deletingLastPathComponent() == normalizedRoot,
                      try !isSymbolicLink(at: normalizedRoot),
                      try !isSymbolicLink(at: normalizedWorkspace)
                else {
                    throw FixtureError.unsafeCreatedFixture
                }
                if fileManager.fileExists(atPath: normalizedWorkspace.path) {
                    try fileManager.removeItem(at: normalizedWorkspace)
                }
                var status = stat()
                let exists = normalizedWorkspace.path.withCString { Darwin.lstat($0, &status) == 0 }
                guard !exists else { throw FixtureError.fixtureRemovalDidNotComplete }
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
            let root = (fixturesRootOverride ?? defaultFixturesRoot(fileManager: fileManager)).standardizedFileURL
            try ensureSafeFixturesRoot(root, fileManager: fileManager)
            removeStaleFixtures(in: root, excluding: validID, fileManager: fileManager, now: now)

            let workspaceURL = root.appendingPathComponent(validID, isDirectory: true)
            var status = stat()
            if workspaceURL.path.withCString({ Darwin.lstat($0, &status) == 0 }) {
                throw FixtureError.fixtureAlreadyExists
            }
            try fileManager.createDirectory(at: workspaceURL, withIntermediateDirectories: false)
            do {
                try fixtureSourceData().write(
                    to: workspaceURL.appendingPathComponent("editor-find.md"),
                    options: .atomic
                )
            } catch {
                try? fileManager.removeItem(at: workspaceURL)
                throw error
            }
            return CreatedFixture(identifier: validID, workspaceURL: workspaceURL, fixturesRoot: root)
        }

        static func validatedIdentifier(_ identifier: String) throws -> String {
            let safeScalars = identifier.unicodeScalars.filter {
                CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
            }
            guard !safeScalars.isEmpty,
                  safeScalars.count <= 64,
                  String(String.UnicodeScalarView(safeScalars)) == identifier,
                  identifier.hasPrefix(identifierPrefix)
            else {
                throw FixtureError.invalidIdentifier
            }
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

        static func cleanupRequestMatches(
            fixtureIdentifier: String,
            cleanupToken: String,
            request: String
        ) -> Bool {
            !cleanupToken.isEmpty && request == cleanupRequest(identifier: fixtureIdentifier, token: cleanupToken)
        }

        private static func defaultFixturesRoot(fileManager: FileManager) -> URL {
            fileManager.temporaryDirectory.appendingPathComponent("PlainsongEditorFindUITests", isDirectory: true)
        }

        private static func fixtureSourceData() -> Data {
            let exactMatches = """
            needle one
            needle two
            needle three
            caseprobe
            CASEPROBE
            wordprobe
            wordprobeTail
            headwordprobe
            """
            let overflowingMatches = String(repeating: "x ", count: 10001)
            return Data((exactMatches + "\n" + overflowingMatches).utf8)
        }

        private static func ensureSafeFixturesRoot(_ root: URL, fileManager: FileManager) throws {
            var status = stat()
            if root.path.withCString({ Darwin.lstat($0, &status) == 0 }) {
                guard (status.st_mode & S_IFMT) == mode_t(S_IFDIR) else {
                    throw FixtureError.unsafeFixturesRoot
                }
                return
            }
            try fileManager.createDirectory(
                at: root,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }

        private static func removeStaleFixtures(
            in root: URL,
            excluding currentID: String,
            fileManager: FileManager,
            now: Date
        ) {
            guard let entries = try? fileManager.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsSubdirectoryDescendants]
            ) else {
                return
            }
            for entry in entries {
                let name = entry.lastPathComponent
                guard name != currentID, name.hasPrefix(identifierPrefix) else { continue }
                guard let values = try? entry.resourceValues(forKeys: [
                    .contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey,
                ]),
                    values.isDirectory == true,
                    values.isSymbolicLink != true,
                    let modified = values.contentModificationDate,
                    now.timeIntervalSince(modified) >= staleFixtureAge
                else { continue }
                try? fileManager.removeItem(at: entry)
            }
        }

        private static func isSymbolicLink(at url: URL) throws -> Bool {
            var status = stat()
            guard url.path.withCString({ Darwin.lstat($0, &status) == 0 }) else {
                return false
            }
            return (status.st_mode & S_IFMT) == mode_t(S_IFLNK)
        }
    }
#endif
