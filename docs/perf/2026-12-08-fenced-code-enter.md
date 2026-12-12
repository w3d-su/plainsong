# Enter on a list item or table row at the end of a 1 MiB document

- Date: 2026-12-08
- Commit: base `e9eb49d` (`origin/main`) vs `a3a409a` (list and table Enter ask the fence
  scanner first); the candidate's `ListEditing` and `TableEditing` Enter paths are the same
  at the branch head
- Environment: Linux x86_64 cloud container (4 vCPU, load average 0.65), Ubuntu 24.04,
  Swift 6.2 (`swift:6.2-noble`), release (`swift build -c release`). MarkdownCore was built
  without the files that need Darwin Foundation (`DocumentSession`, `ExactSourceText`,
  `SVGImageValidator`, text search and statistics); none is on the Enter path. Not
  measured on macOS.
- Fixture: `Fixtures/large-1mb.md` plus a short tail; typing budget 16 ms
  ([release performance gates](../release-performance.md))
- Procedure: one probe executable per side, 12 interleaved pairs alternating
  base-first / head-first; each run reports the median of 30 timed
  `MarkdownEditing.apply(.insertNewline(fileKind: .markdown), to:selection:)` calls on a
  native Swift string, caret at the end, after 3 warm-up calls
- Result: about 0.58 ms added per list or table Enter at the end of 1 MiB; under budget

| Tail after the fixture | Base median | Head median | Paired ratio median |
|---|---:|---:|---:|
| `- item` | 0.0050 ms | 0.5873 ms | 116 |
| `\| c \| d \|` row of a table | 0.0068 ms | 0.5905 ms | 87 |
| `- old` inside an open ```` ```diff ```` block | 0.0046 ms | 0.5732 ms | 124 |

Base ranges: 0.0049-0.0080, 0.0066-0.0110 and 0.0045-0.0072 ms. Head ranges:
0.5621-0.7822, 0.5668-0.7838 and 0.5613-0.7585 ms. In the last row base continued the
list inside the code block, which is the bug; head declines and leaves the newline to the
text view.

The added time is one `MarkdownFenceScanner.openFence` pass over the lines before the
caret. It runs only when Enter lands on a line that parses as a list item or a table row;
plain Enter, character typing and every other helper are unchanged. For the contiguous
Swift string in this probe, the cost grows with the text before the caret, so by
proportion a 20 KB article adds about 0.01 ms.

On macOS the editor passes the `NSTextStorage` string. If neither contiguous UTF-8 nor
a direct UTF-16 pointer is available (e.g. noncontiguous `NSBigMutableString` storage),
`MarkdownFenceScanner.withScanUnits` first copies the **whole document** to a UTF-16
buffer, even for a caret near the start. Only the scan itself stops at the caret.
The same `openFence` call at the end of the same fixture measured 1.191 ms there
(`docs/perf/2026-10-22-one-fence-scanner.md`, Apple M1 Pro, release), so a list or
table Enter at the end of a 1 MiB document should cost about 1.2 ms more on a Mac. That
number is carried over from that measurement, not measured for this change: the macOS
keystroke-to-screen A/B is still open.

Probe (`Sources/Probe/main.swift` of an executable package that depends on each side's
MarkdownCore by path):

```swift
import Foundation
import MarkdownCore

// Times MarkdownEditing.apply(.insertNewline) at the end of the 1 MiB fixture.
let fixture = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
let workloads: [(String, String)] = [
    ("list item", fixture + "\n\n- item"),
    ("table row", fixture + "\n\n| a | b |\n| - | - |\n| c | d |"),
    ("list item inside a fence", fixture + "\n\n```diff\n- old"),
]
var sink = 0
for (name, base) in workloads {
    var text = base
    text.reserveCapacity(base.utf8.count) // a native, contiguous string, as Swift strings are
    let caret = NSRange(location: (text as NSString).length, length: 0)
    func once() -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        let edit = MarkdownEditing.apply(.insertNewline(fileKind: .markdown), to: text, selection: caret)
        let end = DispatchTime.now().uptimeNanoseconds
        sink &+= edit?.replacementString.utf16.count ?? -1
        return Double(end - start) / 1_000_000
    }
    for _ in 0 ..< 3 { _ = once() }
    let samples = (0 ..< 30).map { _ in once() }.sorted()
    print("\(name)\t\(String(format: "%.4f", samples[15]))")
}
if sink == .min { print(sink) }
```
