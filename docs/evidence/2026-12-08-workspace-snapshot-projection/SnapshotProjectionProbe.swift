import Foundation
import WorkspaceKit
import XCTest

final class SnapshotProjectionProbe: XCTestCase {
    func testCapturedSnapshot() {
        let snapshot = WorkspaceFileSnapshot(entries: (0 ... 32000).map { index in
            let shown = index == 32000
            return .init(relativePath: shown ? "README.md" : "file-\(index).txt", kind: shown ? .markdown : .other,
                         identity: "file-\(index)", contentModificationDate: nil,
                         mutationExpectation: .init(identity: .init(device: 1, inode: UInt64(index)), kind: .regularFile))
        })
        for showAll in [false, true] {
            for sample in 0 ..< 6 {
                let start = DispatchTime.now().uptimeNanoseconds
                let tree = WorkspaceFileTree.reconcile(previous: nil, snapshot: snapshot, options: .init(showAllFiles: showAll))
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                XCTAssertEqual(tree.root.children.count, showAll ? 32001 : 1)
                XCTAssertEqual(tree.node(id: "file-32000")?.mutationExpectation, snapshot.entries.last?.mutationExpectation)
                print("PROJECTION all=\(showAll) sample=\(sample) ns=\(elapsed)")
            }
        }
    }

    @MainActor
    func testDirectoryCaptureAndTree() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        for index in 0 ... 2000 {
            let name = index == 2000 ? "README.md" : "file-\(index).txt"
            try Data().write(to: directory.appendingPathComponent(name))
        }
        let scanner = WorkspaceDirectoryScanner()
        for sample in 0 ..< 5 {
            let start = DispatchTime.now().uptimeNanoseconds
            let snapshot = try await scanner.snapshot(root: directory)
            let scanned = DispatchTime.now().uptimeNanoseconds
            let tree = WorkspaceFileTree.reconcile(previous: nil, snapshot: snapshot, options: .init(showAllFiles: false))
            let finished = DispatchTime.now().uptimeNanoseconds
            XCTAssertEqual(snapshot.entries.count, 2001)
            XCTAssertEqual(tree.root.children.map(\.relativePath), ["README.md"])
            print("DIRECTORY sample=\(sample) scan_ns=\(scanned - start) tree_ns=\(finished - scanned) total_ns=\(finished - start)")
        }
    }
}
