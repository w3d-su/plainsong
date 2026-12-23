# Completion after document switches and modified Return or Tab

- Date: 2026-12-23 UTC
- Commit: #395 review fixes on `dc5fb0a9`. The production input digest from the
  [colon study procedure](2026-12-20-completion-colons.md#reproduction) is
  `1a71b5d121f8a77eac7c6df424e651f9b972c0b53f9d8aee6b7a475b6b3d426b`.
- Environment: Apple M1 Pro, macOS 27.0 (26A428), Swift 6.4, arm64, unoptimized
  focused checks. Other builds were active and disk space was limited.
- Fixture: [1 MiB Markdown](../../Fixtures/large-1mb.md), YAML key `title` and
  emoji `:smile` with a visible popup in the prior Release study.
- Procedure: Recompute nearest-rank p95 and counts at or above 16 ms from the
  archived samples. Check source digests and exercise completion behavior locally.
- Result: **Open**. Zero Release or physical typing samples for this revision.
  [Acceptance](../release-performance.md) requires no typing regression and
  physical keystroke-to-screen latency strictly below 16 ms.

## What the existing measurements cover

The [presentation comparison](2026-12-20-completion-presentation.md) predates
the [closing-colon fix](2026-12-20-completion-colons.md). The latter compared
`7746177f` (Main), `05aa5125` (Reviewed) and `22e1c7f7` (Fixed).
Reviewed accepted an unwanted suggestion on all 48 primary edits. Main and
Fixed preserved the colon and newline in all 48. The table covers YAML only,
with 24 edits per build in each series. Times include layout.

| Series | Main p95 (ms) | Fixed p95 (ms) | Main ≥16 ms | Fixed ≥16 ms |
| --- | ---: | ---: | ---: | ---: |
| [Immediate, primary](../evidence/2026-12-20-completion-colons/colon-samples.tsv) | 18.76 | 25.38 | 14 | 12 |
| [Immediate, unrestricted load](../evidence/2026-12-20-completion-colons/supplemental-colons.tsv) | 24.18 | 26.34 | 13 | 20 |
| [100 ms after showing](../evidence/2026-12-20-completion-colons/supplemental-colons.tsv) | 10.36 | 10.21 | 0 | 0 |

The higher immediate p95 warrants a repeat. The primary count alone hides the
slower tail. The separate window probes ran **only on Fixed** across both
contexts. Explicit cancellation took a median 12.03 ms (8 edits). In another
probe the median handler took 12.74 ms immediately and 2.07 ms after waiting
33 ms (16 edits each). These probes cannot attribute the difference between
builds to AppKit. The waits were experimental conditions.

The branch subsequently incorporated `2d7fdfb0`, split out unrelated changes
and changed fence and import parsing. The [December 22 check](2026-12-22-fence-marker-length.md)
timed only the fence prefix function. The input digests of `2d7fdfb0`,
`dc5fb0a9` and this revision all differ from both Main and Fixed in the colon study.

## Current checks and remaining work

All 53 MarkdownCore completion tests passed in a focused XCTest bundle. An
isolated AppKit probe used the pinned STTextView completion controller and a
recording editor double. For current and stale rows, Return and Tab with and
without Option took the expected route in all eight cases. The old controller
swallowed the four Option events. This checks command routing only.

Run the EditorKit binding and completion tests in the full build. Repeat the
hosted Release comparison on the final candidate and its current main baseline
with matching fixtures, test instructions and launch conditions. Include
ordinary typing, pairs, marked input and immediate versus settled popup closure.
Check the first popup after launch separately. Measure physical key-to-screen
latency and complete the [desktop scenarios](../m4-checklist.md#completion-engine),
including live Zhuyin with suggestions visible.
