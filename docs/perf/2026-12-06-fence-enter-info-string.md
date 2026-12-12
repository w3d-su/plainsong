# Enter after an opening fence once it may carry an info string

- Date: 2026-12-06
- Commit: working tree on `e0830182` with the info-string code fence helper
- Environment: macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Swift 6.4, Apple M1 Pro, Debug
  (`swift test`), load average 15–18
- Fixture: generated 1,000,012–1,000,032-UTF-16-unit documents (prose lines with a
  ```` ```js ```` block every 400 lines) in an `NSTextStorage`, read through its bridged
  `string` as the editor does; §12 keystroke budget 16 ms
- Procedure: a temporary EditorKit XCTest, not committed, called
  `MarkdownEditing.apply(.insertNewline(fileKind: .markdown), …)` 200 times per run, five
  runs, on the helper before and after the change; the fastest run is reported per call
- Result: at most 3.1 ms per Enter against the 16 ms budget: pass. The slowest case before
  the change was 3.0 ms.

| Caret | Before | After | Closing fence added |
|---|---|---|---|
| New ```` ```swift ```` at the top | 3.2 µs | 1.4 ms | after only |
| ```` ```swift ```` opening a closed block at the top | 3.1 µs | 3.1 ms | no |
| Bare ```` ``` ```` at the top | 1.6 µs | 1.4 ms | yes |
| New ```` ```swift ```` at the end | 3.1 µs | 3.0 ms | after only |
| Bare ```` ``` ```` at the end | 3.0 ms | 3.0 ms | yes |
| Prose line at the end | 3.3 µs | 3.4 µs | no |

The helper used to scan from the start of the document to the caret's line, and only for a
bare ```` ``` ````. It now runs for ```` ``` ```` with or without an info string and scans from
the start to the end, because whether the line opens a new block or one that is already
closed depends on the lines after it. The cost is one pass over the document at most, the
same as the old helper's worst case (a bare fence on the last line), and it runs only for
Enter with the caret at the end of a fence opener; Enter anywhere else returns before any
scan. The 1.4 ms cases return early on the first unbalanced line; most of their time is
copying the bridged string's UTF-16 buffer, which the scanner does before reading lines.
