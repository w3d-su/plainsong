# iOS 27: whole-line edits above a code block

2026-12-13 (Mac local time) · Apple M4 Pro VM, macOS 26.6.2, Xcode 27 RC
(27A266a), iPhone 17 / iOS 27.0 Simulator. Baseline `de22ecd`, fix `dc12f3e`.

## Full app: saved bytes

The [QA case](https://github.com/w3d-su/plainsong/pull/344#issuecomment-7678359722)
exposed a missed edit, not a document-size limit. In the instrumented baseline,
UIKit reported the insertion of `x` as replacing UTF-16 range {0, 9} with 10
units, then Backspace as replacing {0, 10} with 9. Both batches covered the
whole line including the LF. Tracking was already lost before Backspace.
Direct UITextView calls in the [earlier probe](2026-12-13-ios-fence-backspace.md)
did not establish that this UI path worked.

Starting at offset zero, send three backticks and `swiftx` as separate AXe keys,
Backspace once, Return once and type `let n = 1`. No caret movement. The saved
baseline lacked the new closing marker and LF (102,432 bytes). The uninstrumented
fix saved exactly the expected 102,436 bytes, including the original block and tail.

~~~python
from pathlib import Path
initial = b"\n```\ncode\n```\n" + (b"a" * 63 + b"\n") * 1600
expected = b"```swift\nlet n = 1\n```" + initial
assert Path("saved.md").read_bytes() == expected
~~~

Saved SHA-256: `a306a372fd79378cccc608bd4460165bb488f6e2a47ef3fbf828985e67113884`.

## Release XCTest diagnostic

Use the earlier probe's Release build and timing procedure with the fixture above.
Run baseline, fix, fix, baseline on the same booted simulator. Each run measures
direct calls first, then widens the storage batches for `x` and Backspace with the
attribute edit from `testBackspaceAboveExistingFenceWithLongTail`. Remove the
observer before timing Return. Compare the entire session with the expected blank
line, closer and original document before typing any sentinel. Discard 10 warmups
per case; ranges below are nearest-rank p95 in ms over two runs of 100 each.

| Batch | Revision | x | Backspace | Return | Correct |
|---|---|---:|---:|---:|---:|
| Direct | Baseline | 1.564–1.626 | 2.021–2.138 | 2.006–2.157 | 200/200 |
| Direct | Fix | 1.438–1.505 | 2.051–2.064 | 1.959–2.154 | 200/200 |
| Whole line | Baseline | 1.665–1.673 | 2.034–2.383 | 2.042–2.120 | 0/200 |
| Whole line | Fix | 1.512–1.726 | 2.013–2.100 | 2.078–2.408 | 200/200 |

Whole-line Return does more work after the fix. The direct control has equal
output; its Return ranges overlap. These are synchronous simulator calls, not
key-to-display times. The [physical-device typing gate](../release-performance.md)
remains open.
