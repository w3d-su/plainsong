# Typing after the editor keeps its jumps

- Date: 2026-12-26 (UTC+8)
- Commit: `main` is `b9798dca`. `branch` is the same commit with this change, `Packages/EditorKit/Sources` is
  git tree `e78d8f7d68effc18c7c162a4f4e7c8351508dfdb`.
- Environment: Apple M1 Pro, macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Release builds on AC power. The Mac was
  in use, with a one-minute load of 4.9 to 23.1.
- Fixture: `post.md` from `docs/evidence/2026-12-24-find-query-typing/make-fixture.py`, a synthetic Chinese post of
  20 KB. The caret is at the end of a paragraph in the middle.
- Procedure: `run-both.sh <work> <plain|closed> <rounds>`, then `analyze.py <work>/out-both`, both in
  `docs/evidence/2026-12-26-editor-jump-typing`
- Result: **pass**. The change executes the same number of instructions per key within 0.5%, and no slowdown was
  measured.

## What was compared

An update of the window now takes the editor's own latest selection instead of the one in the selection binding
(`project-reference.md` §6.1). Every key publishes a selection, so the change is on the path of every key.

Both builds were open at once and the driver typed into them in turns, 15 keys each, a key every 150 ms. A launch
counts 79 keys. In `plain`, Find is never used. In `closed`, the query 寫作 is typed first, Escape closes the bar and
the caret walks back to the paragraph, because only `branch` leaves it at the match. Each workload has 20 pairs of
launches.

## Result

The limits were written down before any number was read. The intervals are 95% intervals over the pairs.

| Change per key | plain | closed | Limit |
| --- | ---: | ---: | --- |
| Instructions | +0.10% (-0.17 to +0.37) | +0.11% (+0.04 to +0.18) | within ±0.5% |
| Mean time until the key is drawn | -0.5% (-2.3 to +1.3) | -0.0% (-1.9 to +1.8) | upper end below +3% |
| Both workloads together | -0.3% (-1.5 to +1.0) | | upper end below +2.5% |

For `closed` the instructions are the median of the keys up to 49 M, because Find's count runs beside some keys on
another thread. The mean of all its keys is +0.17% (-0.26 to +0.60). The +0.11% there is above zero and stands for
about 0.05 M of 47.5 M instructions.

Milliseconds until a key is drawn, median / mean / p95 / max:

| Workload | main | branch | Slower pairs | main ≥16 / ≥33.3 | branch ≥16 / ≥33.3 |
| --- | ---: | ---: | ---: | ---: | ---: |
| plain | 12.9 / 13.2 / 17.8 / 51.1 | 12.7 / 13.1 / 17.7 / 50.8 | 7 of 20 | 275 / 1 of 1580 | 261 / 1 of 1580 |
| closed | 13.1 / 13.9 / 20.4 / 42.0 | 13.0 / 13.9 / 20.2 / 63.2 | 9 of 20 | 403 / 2 of 1580 | 415 / 1 of 1580 |

These times end when the main thread has drawn the key. The latency of the display is not included, so they are only
good for comparing the two builds.

## Left out

- One round of `closed` (two pairs), because the screen was locked or another Plainsong ran during it. It was typed
  again.
- Two earlier series against earlier versions of the change. They were stopped when those versions turned out to lose
  jumps, after 12 and 2 pairs, and their times and instruction counts were never read.
- Typing with the find bar open was not measured.

`samples.tar.gz` holds the output of every launch: `out` is what counts, `aside` is what was put aside.
