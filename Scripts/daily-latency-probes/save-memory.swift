import Foundation
import WorkspaceKit

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let text = String(repeating: "a", count: 64 * 1024 * 1024)
let location = try WorkspaceFileSystemLocation(fileURL: destination)
let start = ProcessInfo.processInfo.systemUptime
let outcome = try MarkdownFileStore().save(text: text, at: location, expecting: .missing)
let elapsed = ProcessInfo.processInfo.systemUptime - start
guard case let .committedAndDurable(write) = outcome,
      write.metadata.byteCount == Int64(text.utf8.count),
      let digest = write.sha256Digest,
      digest == "fae972222d455a2eaee1661ad9625502ec3bfc5ec38b87a6eec5afd5107331b5"
else { fatalError("\(outcome)") }
print(String(format: "64 MiB save %.2f ms", elapsed * 1000), digest)
