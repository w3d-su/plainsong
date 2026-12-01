import Foundation
import WorkspaceKit

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let files = FileManager.default
try files.createDirectory(at: root, withIntermediateDirectories: false)
for directory in 0 ..< 32 {
    let name = directory < 16 ? "content/2026/\(directory)" : "node_modules/site/package-\(directory)"
    let parent = root.appendingPathComponent(name)
    try files.createDirectory(at: parent, withIntermediateDirectories: true)
    let count = directory < 16 ? 50 : 250
    for index in 0 ..< count {
        let url = parent.appendingPathComponent(directory < 16 ? "post-\(index).md" : "item-\(index).js")
        try Data("test".utf8).write(to: url)
    }
}

let scanner = WorkspaceDirectoryScanner()
for version in 0 ..< 6 {
    for all in version.isMultiple(of: 2) ? [true, false] : [false, true] {
        let pruning: WorkspaceScanPruning = all ? .none : .ignoredDirectories(retaining: [])
        let start = ProcessInfo.processInfo.systemUptime
        let capture = try await scanner.snapshotCapture(root: root, pruning: pruning)
        let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
        if version > 0 { print(String(
            format: "all=%d entries=%d %.2f ms",
            all ? 1 : 0,
            capture.snapshot.entries.count,
            elapsed
        )) }
    }
}
