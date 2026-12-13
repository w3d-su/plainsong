# Tab at the first and last cells of a table

- Date: 2026-12-13
- Baseline: `7df339a4`. Candidate: `b31cffe`.
- Environment: Apple M4 Pro (Virtual), macOS 26.6.2, Xcode 26.6, Swift Release.
- Fixture: `中文|日本語\n---|---\n韓國|👍🏽尾`, LF, no final newline.

| Command on selected text | Baseline median (µs/call) | Candidate median (µs/call) |
| --- | ---: | ---: |
| Shift-Tab on 中文 | 2.52 | 2.21 |
| Tab on 👍🏽尾 | 2.54 | 2.13 |
| Tab on 韓國 (in-range control) | 2.14 | 2.10 |

Used the [navigation replay](../evidence/2026-12-08-table-navigation-prefix/replay.sh)
compiler command (`swiftc -O -whole-module-optimization`) with the above fixture
in an `NSTextStorage`. For each case, time 1,000 calls to
`MarkdownEditing.apply(.insertTab(backwards:), in: storage, selection: range)`
on the same UTF-16 range using monotonic uptime. Discard the first of 11 batches
per process. Repeat the replay's eight-process order ten times (400 timed batches
per revision per case). Divide each batch duration by 1,000 before taking the median.

The baseline declined both boundary commands. The candidate returned an empty
replacement at a zero-length range and preserved the selection. Both selected
the last cell for the control. These are command timings, not physical input
to display. Ordinary typing does not call this path; the [16 ms typing gate](../release-performance.md)
remains unmeasured.
