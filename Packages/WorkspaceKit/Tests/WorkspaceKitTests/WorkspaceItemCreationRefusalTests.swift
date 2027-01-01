import Foundation
@testable import WorkspaceKit
import XCTest

/// What a folder says about a new item before anything is staged for it.
final class WorkspaceItemCreationRefusalTests: XCTestCase {
    func testAnAccessListCanRefuseOnlyFilesOrOnlyFolders() throws {
        let location = try makeLocation()
        let folder = location.fileURL.deletingLastPathComponent()
        for refused in [WorkspaceFileSystemItemKind.directory, .regularFile] {
            let accepted: WorkspaceFileSystemItemKind = refused == .directory ? .regularFile : .directory
            let entry = "everyone deny " + (refused == .directory ? "add_subdirectory" : "add_file")
            try XCTSkipIf(chmod(["+a", entry], folder) != 0, "This volume does not support extended ACLs")
            defer { _ = try? chmod(["-N"], folder) }

            XCTAssertEqual(refusal(of: refused, at: location), .writeNotPermitted, entry)
            XCTAssertNil(refusal(of: accepted, at: location), entry)
        }
    }

    func testAReadOnlyFolderRefusesEveryItem() throws {
        let location = try makeLocation()
        let folder = location.fileURL.deletingLastPathComponent()
        XCTAssertNil(refusal(of: .regularFile, at: location))
        XCTAssertEqual(try chmod(["555"], folder), 0)
        defer { _ = try? chmod(["755"], folder) }

        XCTAssertEqual(refusal(of: .regularFile, at: location), .writeNotPermitted)
        XCTAssertEqual(refusal(of: .directory, at: location), .writeNotPermitted)
    }

    /// Publishing the staged item needs an exclusive rename, which exFAT and FAT32 do not advertise.
    func testAVolumeWithoutExclusiveRenameRefusesEveryItem() throws {
        let location = try makeLocation()
        for (isReadOnly, reason) in [
            (false, WorkspaceAnchoredFileSystemError.unsupportedVolume), (true, .readOnlyVolume),
        ] {
            let hooks = WorkspaceAnchoredFileSystem.Hooks(volumeWriteCapabilities: { _ in
                .init(isReadOnly: isReadOnly, exclusiveRename: false, swapRename: false)
            })
            XCTAssertEqual(refusal(of: .regularFile, at: location, hooks: hooks), reason)
            XCTAssertEqual(refusal(of: .directory, at: location, hooks: hooks), reason)
        }
    }

    private func refusal(
        of kind: WorkspaceFileSystemItemKind, at location: WorkspaceFileSystemLocation,
        hooks: WorkspaceAnchoredFileSystem.Hooks = .production
    ) -> WorkspaceAnchoredFileSystemError? {
        do {
            try WorkspaceNoFollowItemInspector.requireParentAccepts(kind, at: location, hooks: hooks)
            return nil
        } catch {
            return error as? WorkspaceAnchoredFileSystemError
        }
    }

    private func chmod(_ arguments: [String], _ folder: URL) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/chmod")
        process.arguments = arguments + [folder.path]
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func makeLocation() throws -> WorkspaceFileSystemLocation {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceItemCreationRefusalTests-\(UUID().uuidString)", isDirectory: true)
        let folder = root.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return try WorkspaceFileSystemRootAuthority(rootURL: root).location(relativePath: "notes/new.md")
    }
}
