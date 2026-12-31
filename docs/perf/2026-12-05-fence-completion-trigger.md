# Completion trigger check per keystroke after the fence-info trigger

- Date: 2026-12-05
- Commit: working tree on `f56cdfac` with the fence-info trigger change
- Environment: macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Swift 6.4, Apple M1 Pro, Debug
  (`swift test`), load average 13–16
- Fixture: generated 1,037,000-UTF-16-unit document (17,000 prose lines), caret on its last line;
  §12 keystroke budget 16 ms
- Procedure: a temporary EditorKit XCTest, not committed, called
  `EditorCompletionSupport.shouldTriggerCompletion(replacementString: "t", …)` with both
  bounded prefix autoclosures exactly as `textView(_:shouldChangeTextIn:replacementString:)`
  passes them, 20,000 times per run, five runs; the fastest run is reported per call
- Result: at most 4.9 µs per keystroke against the 16 ms budget: pass

| Caret line | Per keystroke | Opens the list |
|---|---|---|
| Prose, 200 units before the caret | 1.8 µs | no |
| `- item` | 2.5 µs | no |
| ```` ```javascrip ```` | 4.9 µs | yes |
| `text :smil` (emoji, no line scan) | 0.9 µs | yes |

The added work is a backward scan of at most 64 UTF-16 units to the line start
(`linePrefixBeforeSelection`) and, on a line that short, one prefix check. It runs only for a
single typed character that is not already a trigger and does not continue an emoji shortcode.
The cost does not depend on document length. The engine run the trigger starts stays off the
main actor, as before.
