# Typing while link completion is pending

On December 15, 2026, I compared `d378945786a0fb2adf074fdaae65b1023e44694c`
with the working tree on that revision. The candidate's
`MarkdownTextViewCoordinator+TextChanges.swift` SHA-256 was
`8232d5a77c0b8aef568697a326c9d834527812fe70144cf837229e7741941fdb`.
The machine was an arm64 Apple M1 Pro running macOS 27.0 (26A428),
Xcode 27.0 (27A5194q). Both builds used Release with testability.

## Results

Each insertion types `a` at UTF-16 offset 7 of `[link]()`. The
[probe](../evidence/2026-12-15-pending-completion/PendingCompletionTiming.swift)
times the synchronous `STTextView.insertText` call and counts subsequent
`complete` calls after a 5 ms pause outside the timer. It uses a fresh
view for each insertion and sets the pending task or visible state directly.
The test checks the final text, caret and invalidation of the old request.

| Initial state | Build | Requests per 100 insertions | Median ms | p95 ms | Max ms |
| --- | --- | ---: | ---: | ---: | ---: |
| Idle | Baseline | 0 | 0.1873 | 0.4108 | 5.0015 |
| Idle | Candidate | 0 | 0.1793 | 0.4177 | 1.6519 |
| Pending | Baseline | 0 | 0.1779 | 0.4538 | 0.9765 |
| Pending | Candidate | 100 | 0.1643 | 0.3239 | 0.5253 |
| Visible | Baseline | 100 | 0.1764 | 0.4571 | 0.9102 |
| Visible | Candidate | 100 | 0.1726 | 0.3480 | 0.6691 |

The [600 samples](../evidence/2026-12-15-pending-completion/samples.csv)
use baseline, candidate, candidate, baseline order. Each process cycles through
the three states 56 times, discarding six warm-ups per state. The one-minute
load average ranged from 20.24 to 21.39. The table uses nearest-rank p95.
An earlier run interleaved XCTest diagnostics with four idle samples. The
entire comparison was repeated with separate output streams.

The candidate refreshed every pending request. Its idle p95 rose by 0.007 ms.
No synchronous insertion reached 16 ms. These measurements exclude engine
work, the real popup, layout and presentation. The [release typing gate](../release-performance.md)
remains open. `PendingCompletionTests` separately verifies the new `(7, 1)`
replacement range, `[link](alpha.md)` after acceptance and no refresh after
cancellation or a caret move.

## Reproduction

For each arm, export `Packages/EditorKit`, `Packages/MarkdownCore` and
`Packages/SyntaxKit` into a scratch directory. Include the working changes
in the candidate. Copy `PendingCompletionTiming.swift` into
`Packages/EditorKit/Tests/EditorKitTests/` in each copy, build and run
each executable in the stated order with separate output files per launch.

```sh
swift build --package-path Packages/EditorKit --build-tests -c release \
  -Xswiftc -enable-testing --disable-index-store -j 2
xcrun xctest -XCTest EditorKitTests.PendingCompletionTiming/testLinkTyping \
  Packages/EditorKit/.build/release/EditorKitTests.xctest >samples.log 2>tests.log
```
