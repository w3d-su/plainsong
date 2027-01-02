import Darwin
import Foundation
import MarkdownCore
import WorkspaceCore
@testable import WorkspaceKit
import XCTest

/// Guards for file-safety rules that the normal suites cannot reach through injected hooks.
final class WorkspaceSafetyRegressionTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceSafetyRegressionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testATagOrPermissionChangeBeforeTheSwapIsRefused() throws {
        let url = directory.appendingPathComponent("post.md")
        try Data("text".utf8).write(to: url)
        let descriptor = Darwin.open(url.path(percentEncoded: false), O_RDWR | O_CLOEXEC)
        defer { Darwin.close(descriptor) }
        let metadata = try WorkspaceAnchoredFileSystem.regularFileMetadata(descriptor: descriptor)
        XCTAssertEqual(Darwin.fchmod(descriptor, 0o600), 0)

        XCTAssertNoThrow(try WorkspaceAnchoredFileSystem.validateFileContent(descriptor, metadata) { _ in true })
        XCTAssertThrowsError(try WorkspaceAnchoredFileSystem.validateFileContent(
            descriptor, metadata, exactMetadata: true
        ) { _ in true }) { XCTAssertEqual($0 as? WorkspaceAnchoredFileSystemError, .unstable) }
    }

    /// Such work must see the whole folder: a listing cut short would read as "no such entry".
    func testListingIgnoresACancelledTaskWhenTheWorkMustFinish() async throws {
        try Data().write(to: directory.appendingPathComponent("post.md"))
        let path = directory.path
        let work = Task { () throws -> [UInt8]? in
            withUnsafeCurrentTask { $0?.cancel() }
            let parent = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            defer { Darwin.close(parent) }
            XCTAssertThrowsError(try WorkspaceAnchoredFileSystem.storedEntryName(
                parentDescriptor: parent, leaf: "post.md", listsParent: true
            ))
            return try WorkspaceAnchoredFileSystem.$ignoresInheritedTaskCancellation.withValue(true) {
                try WorkspaceAnchoredFileSystem.storedEntryName(
                    parentDescriptor: parent, leaf: "post.md", listsParent: true
                )
            }
        }
        let name = try await work.value
        XCTAssertEqual(name, Array("post.md".utf8))
    }

    func testARecoveryRecordIsWrittenByACancelledTask() async throws {
        let store = DurablePlistStore<TestRecord>(directoryURL: directory.appendingPathComponent("Recovery"))
        let record = TestRecord(id: UUID())
        let work = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try store.upsert(record)
        }
        try await work.value
        XCTAssertEqual(try store.loadAll().map(\.id), [record.id])
    }

    /// The recovery alert shows this error. A full disk cannot be made here, so a file size limit refuses the write.
    func testAFailedRecoveryRecordWriteThrowsTheSystemError() throws {
        let store = DurablePlistStore<TestRecord>(directoryURL: directory.appendingPathComponent("Recovery"))
        let record = TestRecord(id: UUID())
        try store.upsert(record)

        var original = rlimit()
        XCTAssertEqual(Darwin.getrlimit(RLIMIT_FSIZE, &original), 0)
        let previousHandler = Darwin.signal(SIGXFSZ, SIG_IGN)
        var limited = original
        limited.rlim_cur = 16
        XCTAssertEqual(Darwin.setrlimit(RLIMIT_FSIZE, &limited), 0)
        let result = Result { try store.upsert(record) }
        XCTAssertEqual(Darwin.setrlimit(RLIMIT_FSIZE, &original), 0)
        _ = Darwin.signal(SIGXFSZ, previousHandler)

        XCTAssertThrowsError(try result.get()) { XCTAssertEqual(($0 as? POSIXError)?.code, .EFBIG) }
        XCTAssertEqual(try store.loadAll().map(\.id), [record.id], "the record on disk stays whole")
    }

    func testTheTrashReferenceOfASymbolicLinkNamesTheLink() throws {
        let link = directory.appendingPathComponent("link.md")
        try Data("text".utf8).write(to: directory.appendingPathComponent("target.md"))
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "target.md")
        XCTAssertEqual(try WorkspaceItemRecycleRequest(fileURL: link).resolvedFileURL().lastPathComponent, "link.md")
    }

    /// Volumes other than APFS are listed, because ExFAT's name attribute is spelled unlike its listing.
    func testListingTheParentAnswersLikeTheNameAttribute() throws {
        try Data().write(to: directory.appendingPathComponent("Foo.md"))
        try FileManager.default.linkItem(
            at: directory.appendingPathComponent("Foo.md"), to: directory.appendingPathComponent("other.md")
        )
        let parent = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer { Darwin.close(parent) }
        for (leaf, stored) in [("Foo.md", "Foo.md"), ("other.md", "other.md"), ("absent.md", nil)] {
            for listsParent in [true, false] {
                let name = try WorkspaceAnchoredFileSystem.storedEntryName(
                    parentDescriptor: parent, leaf: leaf, listsParent: listsParent
                )
                XCTAssertEqual(name, stored.map { Array($0.utf8) }, "\(leaf) \(listsParent)")
            }
        }
        let devices = Darwin.open("/dev", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer { Darwin.close(devices) }
        XCTAssertFalse(DarwinFS.isAPFS(devices), "/dev is its own file system, so its entries are listed")
        for (leaf, stored) in [("null", Array("null".utf8)), ("absent.md", nil)] {
            XCTAssertEqual(
                try WorkspaceAnchoredFileSystem.storedEntryName(parentDescriptor: devices, leaf: leaf), stored
            )
        }
        try XCTSkipIf(WorkspaceAnchoredFileSystem.directoryIsCaseSensitive(parent), "Case-sensitive volume")
        let variant = try WorkspaceAnchoredFileSystem.storedEntryName(
            parentDescriptor: parent, leaf: "FOO.MD", listsParent: true
        )
        XCTAssertEqual(variant, Array("Foo.md".utf8))
    }

    /// Same size and restored modification time, but different bytes, in a file larger than 4 KB.
    func testContentValidationReadsLargeFilesWhoseModificationTimeWasRestored() throws {
        let url = directory.appendingPathComponent("post.md")
        let original = Data(repeating: UInt8(ascii: "a"), count: 64 * 1024)
        try original.write(to: url)
        let descriptor = Darwin.open(url.path(percentEncoded: false), O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { Darwin.close(descriptor) }
        var before = stat()
        XCTAssertEqual(Darwin.fstat(descriptor, &before), 0)
        let metadata = try WorkspaceAnchoredFileSystem.regularFileMetadata(descriptor: descriptor)

        var changed = UInt8(ascii: "b")
        XCTAssertEqual(Darwin.pwrite(descriptor, &changed, 1, 40000), 1)
        var times = [before.st_atimespec, before.st_mtimespec]
        XCTAssertEqual(Darwin.futimens(descriptor, &times), 0)

        XCTAssertThrowsError(try WorkspaceAnchoredFileSystem.validateFileContent(descriptor, metadata) {
            try WorkspaceAnchoredFileSystem.fileContentsMatch(descriptor: $0, bytes: original)
        }) { XCTAssertEqual($0 as? WorkspaceAnchoredFileSystemError, .changedContent) }
    }

    /// Repeating a search in one workspace generation must still see files changed since the last one.
    func testRepeatedSearchSeesFilesChangedByAnotherProgram() async throws {
        for index in 0 ..< 80 {
            try Data("body text \(index)\n".utf8).write(to: directory.appendingPathComponent("p\(index).md"))
        }
        let snapshot = try await WorkspaceDirectoryScanner().snapshot(root: directory)
        let authority = try WorkspaceFileSystemRootAuthority(rootURL: directory), service = WorkspaceSearchService()
        func matchCount() async -> Int {
            let request = WorkspaceSearchRequest(
                rootAuthority: authority, snapshot: snapshot, workspaceGeneration: 1, queryGeneration: 1,
                query: TextSearchQuery(pattern: "zebra")
            )
            var count = 0
            for await event in service.events(for: request) {
                if case let .fileResult(_, file) = event { count += file.matches.count }
            }
            return count
        }
        let initial = await matchCount()
        XCTAssertEqual(initial, 0)

        let descriptor = Darwin.open(directory.appendingPathComponent("p7.md").path, O_RDWR | O_CLOEXEC)
        defer { Darwin.close(descriptor) }
        var before = stat()
        XCTAssertEqual(Darwin.fstat(descriptor, &before), 0)
        XCTAssertEqual(Darwin.pwrite(descriptor, "zebra", 5, 0), 5)
        let afterEdit = await matchCount()
        XCTAssertEqual(afterEdit, 1)

        XCTAssertEqual(Darwin.pwrite(descriptor, "body ", 5, 0), 5)
        var times = [before.st_atimespec, before.st_mtimespec]
        XCTAssertEqual(Darwin.futimens(descriptor, &times), 0)
        let afterRestoredTime = await matchCount()
        XCTAssertEqual(afterRestoredTime, 0)
    }

    /// Ignore rules are part of the answer, so editing them must change a repeated search too.
    func testRepeatedSearchFollowsAnEditedIgnoreFile() async throws {
        for name in ["draft.md", "post.md"] {
            try Data("zebra\n".utf8).write(to: directory.appendingPathComponent(name))
        }
        let ignoreFile = directory.appendingPathComponent(".gitignore")
        try Data("other.md\n".utf8).write(to: ignoreFile)
        let snapshot = try await WorkspaceDirectoryScanner().snapshot(root: directory)
        let service = WorkspaceSearchService()
        let request = try WorkspaceSearchRequest(
            rootAuthority: WorkspaceFileSystemRootAuthority(rootURL: directory), snapshot: snapshot,
            workspaceGeneration: 1, queryGeneration: 1, query: TextSearchQuery(pattern: "zebra")
        )
        func matchedPaths() async -> [String] {
            var paths: [String] = []
            for await event in service.events(for: request) {
                if case let .fileResult(_, file) = event { paths.append(file.relativePath) }
            }
            return paths
        }
        let initial = await matchedPaths()
        XCTAssertEqual(initial, ["draft.md", "post.md"])

        try Data("draft.md\n".utf8).write(to: ignoreFile)
        let afterEdit = await matchedPaths()
        XCTAssertEqual(afterEdit, ["post.md"])

        try FileManager.default.removeItem(at: ignoreFile)
        let afterRemoval = await matchedPaths()
        XCTAssertEqual(afterRemoval, ["draft.md", "post.md"])
    }

    /// The recycler must act on the captured file, not on whatever now has its old name.
    func testRecyclerHandsOverTheCapturedFileAfterItsNameIsTaken() async throws {
        let url = directory.appendingPathComponent("post.md"), moved = directory.appendingPathComponent("moved.md")
        try Data("original".utf8).write(to: url)
        let request = try WorkspaceItemRecycleRequest(fileURL: url)
        try FileManager.default.moveItem(at: url, to: moved)
        try Data("someone else".utf8).write(to: url)

        let probe = TrashProbe()
        _ = try? await NSWorkspaceItemRecycler(makeFileManager: { probe.manager() }).recycle([request])

        XCTAssertEqual(probe.receivedReferenceFlags, [true])
        XCTAssertEqual(probe.receivedContents, ["original"])
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "someone else")
    }
}

/// Records what would be trashed and refuses, so the test never touches the user's Trash.
private final class TrashProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var flags: [Bool] = []
    private var contents: [String] = []

    var receivedReferenceFlags: [Bool] {
        lock.withLock { flags }
    }

    var receivedContents: [String] {
        lock.withLock { contents }
    }

    func manager() -> FileManager {
        RefusingFileManager(probe: self)
    }

    fileprivate func record(_ url: NSURL) {
        let data = url.filePathURL.flatMap { try? Data(contentsOf: $0) } ?? Data()
        lock.withLock {
            flags.append(url.isFileReferenceURL())
            contents.append(String(decoding: data, as: UTF8.self))
        }
    }
}

private final class RefusingFileManager: FileManager, @unchecked Sendable {
    private let probe: TrashProbe

    init(probe: TrashProbe) {
        self.probe = probe
        super.init()
        _ = Self.trashOverride
    }

    /// Added at run time: a Swift override would receive a bridged `URL` and hide what was passed.
    private static let trashOverride: Bool = {
        typealias Trash = @convention(block) (
            RefusingFileManager, NSURL, UnsafeMutableRawPointer?, AutoreleasingUnsafeMutablePointer<NSError?>?
        ) -> ObjCBool
        let body: Trash = { manager, url, _, error in
            manager.probe.record(url)
            error?.pointee = CocoaError(.featureUnsupported) as NSError
            return false
        }
        return class_addMethod(
            RefusingFileManager.self, NSSelectorFromString("trashItemAtURL:resultingItemURL:error:"),
            imp_implementationWithBlock(body), "B@:@^@^@"
        )
    }()
}

private struct TestRecord: DurablePlistRecord {
    let id: UUID
}
