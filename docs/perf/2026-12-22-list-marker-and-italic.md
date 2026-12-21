# Enter around a list marker and Italic around bold text

- Date: 2026-12-22
- Commit: the change that adds this file, against `main` at `2d7fdfb0`
- Environment: Apple M1 Pro, macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Swift 6.4, Release.
  Simulator tests ran at the same time; the one-minute load average was 181–238.
- Fixture: `Fixtures/large-1mb.md`, a newline and the last line below, in `NSTextStorage`
- Procedure: build the probe below as a Swift package against each revision's
  `Packages/MarkdownCore` with `swift build -c release`, then run
  `.build/release/Probe Fixtures/large-1mb.md` five times in the order main, change,
  change, main. The table gives the median of the ten run medians.
- Result: time per helper call. This is a handler diagnostic, not a pass for the
  [16 ms keystroke-to-screen gate](../release-performance.md); the probe does not insert
  text, lay it out or measure display latency.

| Operation | Last line | Main (µs) | Change (µs) |
| --- | --- | ---: | ---: |
| Enter in the item's content | `- item` | 1,582.3 | 1,526.8 |
| Enter before the marker | `- item` | 1,584.4 | 1.7 |
| Italic on a plain word | `word` | 0.83 | 0.83 |
| Italic on the word inside bold | `**word**` | 0.95 | 1.13 |
| Italic on the selected bold text | `**word**` | 1.58 | 2.64 |

Enter before the marker now returns before the fenced-code check that scans the document.
Italic looks at two characters on each side of each delimiter, and back over any
backslashes before them. When the selection includes a bold delimiter it also reads the
selected text once, which the toggle already copies.

```swift
import AppKit
import MarkdownCore

let fixture = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
let enter = MarkdownEditCommand.insertNewline(fileKind: .markdown)
let italic = MarkdownEditCommand.format(.italic)
var sink = 0
// Suffix after the fixture, selection offset and length inside it, command.
for (name, suffix, offset, length, command) in [
    ("Enter in item content", "- item", 6, 0, enter),
    ("Enter before the marker", "- item", 0, 0, enter),
    ("Italic on a word", "word", 0, 4, italic),
    ("Italic inside bold", "**word**", 2, 4, italic),
    ("Italic on selected bold", "**word**", 0, 8, italic),
] {
    let storage = NSTextStorage(string: fixture + "\n" + suffix)
    let start = storage.length - suffix.utf16.count
    let selection = NSRange(location: start + offset, length: length)
    func run() -> Double {
        let begin = DispatchTime.now().uptimeNanoseconds
        for _ in 0 ..< 20 {
            sink &+= MarkdownEditing.apply(command, in: storage, selection: selection)?
                .replacementString.utf16.count ?? -1
        }
        return Double(DispatchTime.now().uptimeNanoseconds - begin) / 20_000
    }
    _ = run()
    let samples = (0 ..< 31).map { _ in run() }.sorted()
    print("\(name)\t\(samples[15])\t\(samples[29])")
}
print("sink\t\(sink)")
```
