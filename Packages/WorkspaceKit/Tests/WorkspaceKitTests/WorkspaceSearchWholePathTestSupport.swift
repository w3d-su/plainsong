import Darwin
import Foundation
@testable import WorkspaceKit
import XCTest

/// A temporary folder that holds one workspace root and room beside it.
///
/// Everything is written with raw POSIX calls: Foundation decomposes NFC names on the way to the
/// disk, and these tests are about the exact spelling.
struct WholePathTree {
    let parent: String

    var root: String {
        parent + "/workspace"
    }

    func path(_ relativePath: String) -> String {
        root + "/" + relativePath
    }

    func authority() throws -> WorkspaceFileSystemRootAuthority {
        try WorkspaceFileSystemRootAuthority(rootURL: WorkspaceLiteralFileURL.fileURL(path: root, isDirectory: true))
    }

    /// Creates the missing folders on the way, then the file.
    func write(_ text: String, to relativePath: String) throws {
        try Self.write(text, toAbsolutePath: path(relativePath))
    }

    static func write(_ text: String, toAbsolutePath path: String) throws {
        try makeFolder(path.split(separator: "/").dropLast().reduce(into: "") { $0 += "/" + $1 })
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        try check(descriptor, path)
        defer { close(descriptor) }
        try writeBytes(text, to: descriptor)
    }

    /// Writes over the start of the same file.
    func overwrite(_ relativePath: String, with text: String) throws {
        let descriptor = open(path(relativePath), O_WRONLY | O_CLOEXEC)
        try Self.check(descriptor, relativePath)
        defer { close(descriptor) }
        try Self.writeBytes(text, to: descriptor)
    }

    static func writeBytes(_ text: String, to descriptor: Int32) throws {
        let bytes = Array(text.utf8)
        guard Darwin.write(descriptor, bytes, bytes.count) == bytes.count else { throw POSIXError(.EIO) }
    }

    static func makeFolder(_ path: String) throws {
        var folder = ""
        for component in path.split(separator: "/") {
            folder += "/" + component
            if mkdir(folder, 0o755) != 0, errno != EEXIST, errno != EROFS, errno != EISDIR {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
        }
    }

    static func check(_ result: Int32, _ what: String) throws {
        guard result < 0 else { return }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: what])
    }

    /// Whether another case of an existing name still opens it on this volume.
    func ignoresCase(of relativePath: String) -> Bool {
        access(path(relativePath.uppercased()), F_OK) == 0
    }

    /// Changes only the letter case of the root's name. Returns false, with nothing renamed, when
    /// the volume is case-sensitive: the old spelling would not lead to the root any more.
    func renameRootCase() throws -> Bool {
        let renamed = parent + "/WORKSPACE"
        guard access(renamed, F_OK) == 0 else { return false }
        try Self.check(rename(root, renamed), "root")
        return true
    }

    /// What the workspace path names now, opened again from the root's name without any link.
    func current(_ relativePath: String, maximumByteCount: Int = .max) -> WholePathOutcome? {
        let descriptor = open(path(relativePath), O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
              let data = try? FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).readToEnd() ?? Data()
        else { return nil }
        return .success(data.prefix(maximumByteCount), WorkspaceCoherentFileReader.metadata(from: status))
    }
}

enum WholePathOutcome: Equatable {
    case success(Data, WorkspaceCoherentFileMetadata)
    case failure(WorkspaceAnchoredFileSystemError)
    case unexpectedError(String)

    var error: WorkspaceAnchoredFileSystemError? {
        guard case let .failure(error) = self else { return nil }
        return error
    }
}

enum WholePathOperation: CaseIterable {
    case read
    case validate

    /// A validation has no bytes, so its outcome carries empty data.
    func current(_ relativePath: String, in tree: WholePathTree, maximumByteCount: Int = .max) -> WholePathOutcome? {
        tree.current(relativePath, maximumByteCount: self == .read ? maximumByteCount : 0)
    }

    /// Main's walk through every folder.
    func old(
        _ location: WorkspaceFileSystemLocation,
        maximumByteCount: Int = 1 << 20,
        hooks: WorkspaceAnchoredFileSystem.Hooks = .production
    ) -> WholePathOutcome {
        outcome {
            guard self == .read else {
                return try (Data(), WorkspaceAnchoredFileSystem.validate(location, hooks: hooks))
            }
            let result = try WorkspaceAnchoredFileSystem.read(
                location, maximumByteCount: maximumByteCount, hooks: hooks
            )
            return (result.data, result.metadata)
        }
    }

    /// The single open of the whole path.
    func new(
        _ location: WorkspaceFileSystemLocation,
        maximumByteCount: Int = 1 << 20,
        hooks: WorkspaceAnchoredFileSystem.Hooks = .production
    ) -> WholePathOutcome {
        outcome {
            guard self == .read else {
                return try (Data(), WorkspaceAnchoredFileSystem.validateWholePath(location, hooks: hooks))
            }
            let result = try WorkspaceAnchoredFileSystem.readWholePath(
                location, maximumByteCount: maximumByteCount, hooks: hooks
            )
            return (result.data, result.metadata)
        }
    }

    private func outcome(_ body: () throws -> (Data, WorkspaceCoherentFileMetadata)) -> WholePathOutcome {
        do {
            let (data, metadata) = try body()
            return .success(data, metadata)
        } catch let error as WorkspaceAnchoredFileSystemError {
            return .failure(error)
        } catch {
            return .unexpectedError(String(describing: error))
        }
    }
}

extension XCTestCase {
    func makeWholePathTree() throws -> WholePathTree {
        let temporary = try XCTUnwrap(realpath(NSTemporaryDirectory(), nil))
        defer { free(temporary) }
        let parent = String(cString: temporary) + "/WholePath-" + UUID().uuidString
        try WholePathTree.makeFolder(parent + "/workspace")
        addTeardownBlock { try? FileManager.default.removeItem(atPath: parent) }
        return WholePathTree(parent: parent)
    }

    /// Restores the mode before the tree is removed: teardown blocks run last in, first out.
    func setMode(_ mode: mode_t, of path: String) throws {
        try WholePathTree.check(chmod(path, mode), path)
        addTeardownBlock { chmod(path, 0o755) }
    }
}

/// One path of the zoo, what reading it must give, and whether it is the stored spelling of a file.
struct WholePathZooEntry {
    enum Expected {
        case text(String)
        case error(WorkspaceAnchoredFileSystemError)
    }

    let path: String
    let expected: Expected
    var isCanonical = false
    /// The walk's error where it differs from `expected`.
    var oldError: WorkspaceAnchoredFileSystemError?
}

extension XCTestCase {
    /// Every kind of path a workspace can name, in one tree.
    func makeWholePathZoo(in tree: WholePathTree) throws -> [WholePathZooEntry] {
        try XCTSkipIf(geteuid() == 0, "Permissions do not bind root")
        return try makeZooFiles(in: tree) + makeZooLinks(in: tree) + makeZooPermissions(in: tree) + [
            .init(path: "missing.md", expected: .error(.missing)),
            .init(path: "missing/post.md", expected: .error(.missing)),
            .init(path: "nested/a/missing.md", expected: .error(.missing)),
            .init(path: "nested", expected: .error(.notRegularFile)),
            .init(path: "nested/a/b", expected: .error(.notRegularFile)),
            .init(path: "plain.md/post.md", expected: .error(.missing)),
            .init(path: "nested/a/b/post.md/deeper/post.md", expected: .error(.missing)),
            .init(path: String(repeating: "x", count: 253) + ".md", expected: .error(.unreadable)),
        ]
    }

    private func makeZooFiles(in tree: WholePathTree) throws -> [WholePathZooEntry] {
        let files = [
            "plain.md": "plain 內容 text",
            "empty.md": "",
            "nested/a/b/post.md": "nested text",
            "文章/第一篇 草稿.md": "中文內容",
            " leading and  double spaces .md": "spaces",
            "caf\u{E9}.md": "stored as NFC",
            "re\u{301}sume\u{301}/note.md": "stored as NFD",
            String(repeating: "n", count: 252) + ".md": "255 bytes of ASCII",
            String(repeating: "字", count: 84) + ".md": "255 bytes of UTF-8",
            (0 ..< 60).map { "level-\($0)/" }.joined() + "deep.md": "sixty folders down",
        ]
        for (path, text) in files {
            try tree.write(text, to: path)
        }
        var entries = files.map { WholePathZooEntry(path: $0, expected: .text($1), isCanonical: true) }
        // APFS and HFS+ open either normalization of a stored name.
        if access(tree.path("cafe\u{301}.md"), F_OK) == 0 {
            entries.append(.init(path: "cafe\u{301}.md", expected: .text("stored as NFC")))
            entries.append(.init(path: "r\u{E9}sum\u{E9}/note.md", expected: .text("stored as NFD")))
        }
        if tree.ignoresCase(of: "plain.md") {
            entries.append(.init(path: "Plain.md", expected: .text("plain 內容 text")))
            entries.append(.init(path: "nested/A/b/post.md", expected: .text("nested text")))
        }
        return entries
    }

    private func makeZooLinks(in tree: WholePathTree) throws -> [WholePathZooEntry] {
        try WholePathTree.write("outside", toAbsolutePath: tree.parent + "/outside/post.md")
        let links = [
            "link-in.md": "plain.md",
            "link-out.md": "../outside/post.md",
            "link-absolute.md": tree.path("plain.md"),
            "dangling.md": "nowhere.md",
            "loop.md": "loop.md",
            "linked": "nested",
            "linked-out": "../outside",
            "dangling": "nowhere",
        ]
        for (link, target) in links {
            try WholePathTree.check(symlink(target, tree.path(link)), link)
        }
        try WholePathTree.check(mkfifo(tree.path("pipe.md"), 0o644), "pipe.md")
        return links.keys.map { .init(path: $0, expected: .error(.symbolicLink)) } + [
            .init(path: "linked/a/b/post.md", expected: .error(.symbolicLink)),
            .init(path: "linked/a/missing.md", expected: .error(.symbolicLink)),
            .init(path: "linked-out/post.md", expected: .error(.symbolicLink)),
            .init(path: "dangling/post.md", expected: .error(.symbolicLink)),
            .init(path: "pipe.md", expected: .error(.notRegularFile)),
        ]
    }

    private func makeZooPermissions(in tree: WholePathTree) throws -> [WholePathZooEntry] {
        for path in ["locked.md", "write-only.md", "denied.md", "locked/post.md", "listed/post.md", "search/post.md"] {
            try tree.write(path, to: path)
        }
        try denyReadingWithACL(tree.path("denied.md"))
        let modes: [(path: String, mode: mode_t)] = [
            ("locked.md", 0), ("write-only.md", 0o222), ("locked", 0), ("listed", 0o444), ("search", 0o111),
        ]
        for (path, mode) in modes {
            try setMode(mode, of: tree.path(path))
        }
        // An unreadable file still has a canonical spelling, but not one behind a folder that
        // cannot be searched.
        return ["locked.md", "write-only.md", "denied.md"]
            .map { .init(path: $0, expected: .error(.unreadable), isCanonical: true) }
            + ["locked", "locked/post.md", "locked/missing.md", "listed/post.md"]
            .map { .init(path: $0, expected: .error(.unreadable)) } + [
                // The walk opens each folder for reading. One open of the whole path needs only
                // the search permission, like every other program that opens this file.
                .init(
                    path: "search/post.md", expected: .text("search/post.md"), isCanonical: true,
                    oldError: .unreadable
                ),
            ]
    }

    private func denyReadingWithACL(_ path: String) throws {
        let text = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:read\n"
        let list = try XCTUnwrap(acl_from_text(text), String(cString: strerror(errno)))
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        try WholePathTree.check(acl_set_file(path, ACL_TYPE_EXTENDED, list), path)
    }
}
