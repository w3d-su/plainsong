# Fence completion, Enter and italic handler timings

Measured on 2026-12-06 against `65d93ef` and the local #344 follow-up based on it.
Both copies of MarkdownCore were built with `swift build -c release` on an M1 Pro,
macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Swift 6.4.

The fixture was an `NSTextStorage` containing a closed `ts` block, 25,575 lines of
ASCII prose and an unclosed `js` opener (1,048,597 UTF-16 units). The completion
workspace had `tsx` first in its history. For italic, the first line was `**word**`
with `*word*` selected. A temporary `swiftc -O` harness linked each package build,
called `CompletionEngine.complete` or `MarkdownEditing.apply` ten times to warm up,
then timed 150 individual calls with `DispatchTime`. Each comparison ran in
baseline, candidate, candidate, baseline order.

| Operation | Baseline median (ms) | Candidate median (ms) | Baseline p95 (ms) | Candidate p95 (ms) |
|---|---:|---:|---:|---:|
| Complete `ts` | 0.0059–0.0059 | 0.0062–0.0064 | 0.0068–0.0161 | 0.0084–0.0084 |
| Enter on the first, closed opener | 1.459–2.068 | 0.452–0.574 | 5.592–16.998 | 0.790–2.660 |
| Enter on the last, unclosed opener | 1.093–1.260 | 0.904–0.966 | 3.316–4.614 | 1.412–1.766 |
| Italic on the inner selection | 0.0009–0.0009 | 0.0008–0.0009 | 0.0010–0.0010 | 0.0008–0.0009 |

The table shows both runs per build during the second comparison. The candidate
preserved `ts`, returned the first opener to the native newline path and added italic
to bold. The baseline selected `tsx`, requested an extra fence and removed bold.
Both versions closed the final opener.

An earlier comparison overlapped other builds. The last-opener p95 reached 25.462 ms
on the baseline and 69.840 ms on the candidate. Both exceeded the 16 ms budget
under that load. The second comparison stayed under 2.7 ms at p95 on the candidate.

On 2026-12-22 the Italic change moved to
[#409](https://github.com/w3d-su/plainsong/pull/409). Its row above describes that
pull request, not this branch.

These measurements cover the helpers. The [release typing gate](../release-performance.md)
measures keyboard input through display and remains unverified by this probe.
