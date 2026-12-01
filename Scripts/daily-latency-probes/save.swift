import Foundation
import WorkspaceKit

let scratch = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let store = MarkdownFileStore()
for fixture in ["meeting-notes.md", "perf-100kb.md", "large-1mb.md", "10MiB.md"] {
    let base = try String(
        contentsOfFile: "Fixtures/" + (fixture == "10MiB.md" ? "large-1mb.md" : fixture),
        encoding: .utf8
    )
    let source = String(repeating: base, count: fixture == "10MiB.md" ? 10 : 1)
    let path = scratch.appendingPathComponent(fixture)
    try Data(source.utf8).write(to: path, options: .withoutOverwriting)
    let location = try WorkspaceFileSystemLocation(fileURL: path)
    let read = try store.loadResult(at: location)
    var digest = read.sha256Digest
    var identity = read.metadata.identity
    for version in 0 ..< 8 {
        let next = source + "\n\(version)\n"
        let start = ProcessInfo.processInfo.systemUptime
        #if BASELINE
            let nextDigest = WorkspaceSearchContentFingerprint(text: next).sha256Digest
        #endif
        let result = try store.save(
            text: next,
            at: location,
            expecting: .existingContent(identity, sha256Digest: digest)
        )
        let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
        guard case let .committedAndDurable(write) = result else { fatalError("\(result)") }
        #if BASELINE
            digest = nextDigest
        #else
            digest = write.sha256Digest!
        #endif
        identity = write.metadata.identity
        if version > 0 { print(String(format: "%@ %d %.2f ms", fixture, version, elapsed)) }
    }
    precondition(try! store.loadResult(at: location).sha256Digest == digest)
}
