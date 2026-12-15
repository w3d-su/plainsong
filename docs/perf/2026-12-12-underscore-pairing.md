# Typing after connector punctuation

- Date: 2026-12-12
- Commit: `f0cb86f` vs `bb675f7`
- Environment: Apple M4 Pro (Virtual), macOS 26.6.2, Xcode 26.6, Swift 6.3.3, Release
- Fixture: `Fixtures/large-1mb.md`, a newline and the suffix below in `NSTextStorage`
- Procedure: build the probe below against each revision's MarkdownCore with
  `swift build -c release`, then run `.build/release/Probe Fixtures/large-1mb.md`
  from the fixture's repository root (adjust the binary path as needed). Alternate
  which revision runs first across ten pairs. Report the median of the ten run
  medians, each from 31 batches of 1,000 calls after one warm-up batch.
- Result: median handler cost in ns/call. Both repeated-underscore cases declined
  pairing in the candidate and took about 0.5 µs per call. The unchanged space
  control varied from 434–546 ns across baseline runs. This is a handler diagnostic,
  not a pass for the [16 ms keystroke-to-screen gate](../release-performance.md);
  the probe does not insert text, lay it out or measure display latency.

| Suffix | Input | Base | Candidate |
| --- | --- | ---: | ---: |
| `foo_` | `_` | 547 | 504 |
| `__` | `_` | 498 | 479 |
| `foo` | `_` | 469 | 484 |
| space | `_` | 484 | 526 |
| `_` | `"` | 515 | 510 |

```swift
import AppKit
import MarkdownCore

let fixture = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
var sink = 0
for (suffix, key) in [("foo_", "_"), ("__", "_"), ("foo", "_"), (" ", "_"), ("_", "\"")] {
    let storage = NSTextStorage(string: fixture + "\n" + suffix)
    let caret = NSRange(location: storage.length, length: 0)
    let command = MarkdownEditCommand.type(key, fileKind: .markdown)
    func run() -> UInt64 {
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0 ..< 1000 {
            let result = MarkdownEditing.apply(command, in: storage, selection: caret)
            sink &+= result?.replacementString.utf16.count ?? -1
        }
        return DispatchTime.now().uptimeNanoseconds - start
    }
    _ = run()
    let samples = (0 ..< 31).map { _ in run() }.sorted()
    print(Double(samples[15]) / 1000)
}
print(sink)
```
