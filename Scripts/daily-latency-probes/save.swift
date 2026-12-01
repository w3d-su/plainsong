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
    #if PREPARED_AUTOSAVE
        var previous = read.file.text
    #endif
    for version in 0 ..< 8 {
        let next = source + "\n\(version)\n"
        #if PREPARED_AUTOSAVE
            let prepareStart = ProcessInfo.processInfo.systemUptime
            let prepared = next.utf8.count >= 512 * 1024
                ? WorkspacePreparedMarkdownSave(text: next, previousText: previous) : nil
            let preparation = (ProcessInfo.processInfo.systemUptime - prepareStart) * 1000
            previous = next
        #endif
        let start = ProcessInfo.processInfo.systemUptime
        #if BASELINE
            let nextDigest = WorkspaceSearchContentFingerprint(text: next).sha256Digest
        #endif
        let expectation = WorkspaceNoFollowFileWriteExpectation.existingContent(identity, sha256Digest: digest)
        #if PREPARED_AUTOSAVE
            let result = try prepared.map { try store.save($0, at: location, expecting: expectation) }
                ?? store.save(text: next, at: location, expecting: expectation)
        #else
            let result = try store.save(text: next, at: location, expecting: expectation)
        #endif
        let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
        guard case let .committedAndDurable(write) = result else { fatalError("\(result)") }
        #if BASELINE
            digest = nextDigest
        #else
            digest = write.sha256Digest!
        #endif
        identity = write.metadata.identity
        if version > 0 { print(String(format: "%@ %d %.2f ms", fixture, version, elapsed)) }
        #if PREPARED_AUTOSAVE
            if version > 0 { print(String(format: "prepare %@ %d %.2f ms", fixture, version, preparation)) }
        #endif
    }
    precondition(try! store.loadResult(at: location).sha256Digest == digest)
}
