# Typing while Find keeps a query, main against the change

- Date: 2026-12-24 (UTC+8)
- Commit: main `e71abc345951b18475d96ac422576093e75ddd55`, and the same commit with this change
  (`App/` is git tree `9d0007d4bd04146cada058a713c09c90f8aae31b`)
- Environment: Apple M1 Pro (6 performance and 2 efficiency cores), 16 GB, macOS 27.0 (26A428),
  Xcode 27.0 (27A5194q), arm64 Release, AC power. The Mac was in use: the one-minute load average
  was 4.4 to 25.6 at the launches that count.
- Fixture: a generated 20 KB Chinese post with 73 matches of the query `寫作`. The typing budget is 16
  ms from key to screen ([release performance gates](../release-performance.md)).
- Procedure: 154 launches in the order main, change, change, main, compared pair by pair. 10 of the
  77 pairs were left out, see Limits. Commands below.
- Result: with a query kept behind a closed find bar, the median key takes 12 ms instead of 34 to 36
  ms, and at least 29 of 649 keys miss the budget instead of all. No slowdown was found without a
  query, or with the bar open and a key every 100 or 175 ms. With a key every 200 ms six pairs are
  too few to tell from the times alone. Keys with the bar open still miss the budget. Physical
  key-to-screen latency was not measured, so **the release typing gate stays open**.

When Escape closes the find bar, its query stays for ⌘G. On main every later key then cancelled
Find's navigation twice, and each cancel published `AppState`, which updates the whole window. A key
that came after Find had counted again published twice more: it cleared the counter, and Find filled
it again about 150 ms later. The change stops this behind a closed bar and leaves the open bar as it
was, for the reason given below. The rule is in [gate F4](../editor-find-gates.md).

## What was typed and timed

A driver inside the app posts each key at a fixed time from its own thread and types it through
`NSTextInputClient`, about 5,000 characters into the document. A key's time runs from then until the
main thread has drawn the character, so it includes waiting for a busy main thread.

The driver cannot see drawing, so its end is inferred. It is the end of the main thread pass that
handles the key, or of a second pass that starts within 8 ms. 2,326 of the 9,086 keys had such a
second pass, 1,348 of them while updating the window. The two together execute as many instructions
as the single pass of other keys of the same kind. Everything else, highlighting first, is not
included. It starts at least 23 ms after the first pass, apart from 11 stray passes that came after
the key was already drawn.

- **Closed:** Find… was used and Escape closed its bar, so only the query is left. A key every 150
  ms comes before Find has counted again, one every 175 ms at about that time.
- **Plain:** Find was never used. 150 ms is exactly 18 frames of a 120 Hz display, so all keys of a
  launch meet the display at the same point of a frame. A key every 153 ms spreads them over it.
- **Open:** the bar is still open. A key every 100 ms comes before Find has counted again, one every
  175 ms at about that time, and one every 200 ms often after it.

Every launch first types 40 characters that are not timed, to pass a stall at the first line wrap
that every version has. Then it types 65 timed keys. The first five of them and the last one are not
counted.

## Results

Milliseconds until the key is drawn, as median / mean / p95 / max. The change is the median
difference between the means of neighbouring launches, with its range. The last two columns count
the keys that took at least 16 ms and at least 33.3 ms.

| Workload | main | change | Change of the mean | Pairs slower | main ≥16 / ≥33.3 | change ≥16 / ≥33.3 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Closed, 150 ms | 34.5 / 34.4 / 39.9 / 44.4 | 12.0 / 12.4 / 15.5 / 23.0 | −22.0 (−23.6 to −20.5) | 0 of 5 | 295 / 208 of 295 | 13 / 0 of 295 |
| Closed, 175 ms | 36.0 / 36.7 / 44.2 / 63.5 | 11.5 / 11.4 / 15.8 / 20.0 | −25.1 (−26.0 to −24.8) | 0 of 6 | 354 / 279 of 354 | 16 / 0 of 354 |
| Plain, 150 ms | 12.3 / 12.7 / 17.1 / 21.8 | 12.7 / 12.9 / 17.1 / 20.4 | +0.3 (−1.4 to +2.2) | 4 of 6 | 35 / 0 of 354 | 31 / 0 of 354 |
| Plain, 153 ms | 12.0 / 12.3 / 16.4 / 41.1 | 12.0 / 12.4 / 16.5 / 37.5 | +0.1 (−1.3 to +0.8) | 7 of 12 | 47 / 1 of 708 | 43 / 2 of 708 |
| Open, 100 ms | 35.2 / 35.3 / 38.5 / 90.3 | 35.6 / 35.8 / 38.6 / 162.0 | +0.7 (−2.3 to +2.7) | 10 of 16 | 944 / 770 of 944 | 944 / 799 of 944 |
| Open, 175 ms | 38.4 / 39.0 / 43.4 / 109.4 | 38.4 / 38.6 / 44.0 / 103.5 | −0.3 (−4.7 to +1.5) | 8 of 16 | 944 / 874 of 944 | 944 / 869 of 944 |
| Open, 200 ms | 54.2 / 67.3 / 114.9 / 152.0 | 51.6 / 70.4 / 122.5 / 319.1 | +2.8 (−2.0 to +9.5) | 4 of 6 | 354 / 354 of 354 | 354 / 354 of 354 |

Behind a closed bar every pair is faster, and a key executes as many instructions as when Find was
never used: 47 million instead of 157 million.

| All pairs of a kind together | Change of the mean | 95% interval | Pairs slower |
| --- | ---: | ---: | ---: |
| Plain | +0.1 ms | −0.4 to +0.5 ms | 11 of 18 |
| Open | +0.5 ms | −0.3 to +1.3 ms | 22 of 38 |

With the bar open the change publishes exactly what main does, and a key executes as many
instructions (+0.1%, 95% interval −0.8% to +1.0%). Its first 16 pairs that count still looked 2.4%
slower (−0.3% to +5.2%). So 24 more pairs were measured at 100 and 175 ms, a number fixed before
they started. The 22 of them that count show no change on their own: −0.1% (−2.1% to +1.9%), 11 of
22 slower.

Most of the early 2.4% came from the six pairs at 200 ms (+3.1 ms, −1.7 to +7.8). The added pairs
skip that speed, so there the times alone do not rule out a slowdown. What a key does is the same:
as many instructions as on main (within 2%), and 169 keys that have to clear the counter against
171.

## Why the open bar stays as it is

A first version of this change skipped the cancel with the bar open too. It was measured the same
way:

| First version | main | first version | Change of the mean | Pairs slower | main ≥16 / ≥33.3 | first version ≥16 / ≥33.3 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Open, 100 ms | 35.2 / 35.1 / 37.7 / 40.2 | 12.4 / 12.5 / 17.1 / 20.7 | −22.3 (−23.8 to −21.9) | 0 of 5 | 295 / 248 of 295 | 26 / 0 of 295 |
| Open, 175 ms | 37.0 / 38.8 / 48.8 / 99.3 | 10.2 / 44.0 / 97.9 / 113.6 | +6.1 (+0.4 to +9.0) | 6 of 6 | 354 / 286 of 354 | 174 / 174 of 354 |
| Open, 200 ms | 41.7 / 59.6 / 98.2 / 109.0 | 59.7 / 42.4 / 82.8 / 102.2 | −17.4 (−19.7 to −14.3) | 0 of 6 | 354 / 310 of 354 | 186 / 186 of 354 |

At a key every 175 ms it was slower than main in every pair. Find waits 150 ms after a key before it
counts again, and that wait starts only when the main thread is free. On main the window update of
each key keeps the thread busy, so the counter came back about 190 ms after the key (median). In the
first version it came back after about 166 ms, just before the next key. That key had to wait until
the window showed the counter, and then cleared it again, which updates the window once more.

Typing may not become slower at any speed, so the cancel stays while the bar is open. To make the
open bar fast, the counter and the highlight must stop updating the whole window first.

## Limits

- The keyboard, the input method's own process and the display are not in the numbers.
- The window was invisible and never took the focus, so that the person at the Mac could go on
  working. The process had the scheduling role of a frontmost app.
- A pair counts only if both its launches began at a one-minute load below 26, the load that the
  script waits for. During a part of the Plain series a file search, a backup and the packing of an
  old build ran on the Mac. The rule was fixed before the numbers of that series were looked at. It
  left out `swept` 3/4, 15/16, 17/18, 19/20 and 21/22 and `between` 7/8. `swept` was stopped after
  launch 22, in the middle of a round, and began a new one at launch 23.
- A pair also counts only if both launches typed at the same place. Find's jump to the match is
  usually not applied in an invisible window, on main as well. In one launch of main and three of
  the change it was, just before the driver placed the caret, so they typed into another, shorter
  paragraph. This left out `closed` 7/8, `fast` 5/6 and 31/32 and `between` 15/16, and `fast` 9/10
  of the first version. The rule came after the numbers of the first two were known. With `closed`
  7/8 the first row of the table reads 34.4 / 34.3 / 39.5 / 44.4 and 12.2 / 12.6 / 17.3 / 23.0 ms,
  with 29 of 354 keys of 16 ms or more in the change.
- Both builds have single stalls, up to 152 ms on main and 319 ms in the change. They were not
  traced.
- No preview was open. One Mac, in use.

## Reproduce

The scripts and the output of every launch are in
[`docs/evidence/2026-12-24-find-query-typing`](../evidence/2026-12-24-find-query-typing). Run this
at the root of a checkout that has this record. `../main` and `../change` are checkouts of the two
measured versions. The builds are signed under their own bundle identifier and use an empty home
folder, so an installed Plainsong keeps its settings. Close it first: the driver does not start
beside another Plainsong.

```sh
evidence=docs/evidence/2026-12-24-find-query-typing; work=$(mktemp -d)
python3 $evidence/make-fixture.py "$work"
clang -dynamiclib -fobjc-arc -O2 -mmacosx-version-min=14.0 -framework AppKit \
  -o "$work/typing-driver.dylib" $evidence/typing-driver.m
$evidence/build-release.sh ../main "$work" main && $evidence/build-release.sh ../change "$work" branch
for workload in closed closed175 plain fast between open; do $evidence/run-typing.sh "$work" $workload 3; done
$evidence/run-typing.sh "$work" swept 6
python3 $evidence/analyze.py "$work/out"
```

To analyse the archived launches instead: `tar -xzf $evidence/samples.tar.gz -C "$work"`, then
`analyze.py` on `$work/out`, or on `$work/out-first` for the open bar in the first version. The
scripts call the change `branch`. Their names for the other workloads are `closed` and `closed175`
(Closed), `plain` and `swept` (Plain), `fast`, `between` and `open` (Open), in the order of the
table.
