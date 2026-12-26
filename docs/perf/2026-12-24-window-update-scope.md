# Typing around saves, Zhuyin phrases and a search left behind, main against PR #413

- Date: 2026-12-24 (UTC+8); the control workload on 2026-12-23
- Commit: main `a102dcd34461b05ddef6167bd5fdc060beec74bb` and PR #413 at
  `b4e7fe2afc04f8bfdc24eb5eecf6feb2e35d7d2e`, two commits on top of it
- Environment: Apple M1 Pro (6 performance and 2 efficiency cores), 16 GB, macOS 27.0 (26A428),
  Xcode 27.0 (27A5194q), arm64 Release, AC power. The Mac was in use: the one-minute load
  average was 7 to 110 at the launches.
- Fixture: a generated 20 KB Chinese post, a generated folder of 200 such posts and 212 images,
  and `Fixtures/large-1mb.md`. The typing budget is 16 ms from key to screen
  ([release performance gates](../release-performance.md)).
- Procedure: 76 launches in the order main, PR, PR, main. Commands below.
- Result: the first key after a save takes 19 ms instead of 41 to 45 ms, and the stalls at the
  start of a Zhuyin phrase and with a search left behind are gone. **In plain typing the second
  and third key after a save take 3 to 4 ms longer.** Zhuyin phrases typed after a pause do not
  show this. **In a phrase typed right after a commit the third key takes 2 to 3 ms longer**, on
  small samples, while the phrase as a whole is faster. The owner accepted the first cost on
  2026-12-24 and the second on 2026-12-26, as exceptions to [§12](../../project-reference.md),
  which rejects a pull request that slows typing. Physical key-to-screen latency was not measured,
  so **the release typing gate stays open**.
- Correction, 2026-12-26: this record first pooled the second and third key of all Zhuyin phrases
  and said that Zhuyin does not show the cost. The samples are the same; `analyze.py` now reports
  those keys apart.

The [decision](../decisions/2026-12-23-publish-typing-changes-only-where-they-show.md) describes
the change. An [earlier probe](2026-11-20-appstate-typing-redraw.md) counted no window update
during steady typing and saw no reason to change the publishers for it. That still holds: the
steady workload below shows no difference. The updates come with saves, pauses and phrases.

## What was typed and timed

A driver inside the app posts each key at a fixed time from its own thread and types it through
`NSTextInputClient`, 5,000 to 6,400 characters into the document. A key's time runs from then
until the main thread has drawn the character, so it includes waiting for a busy main thread.

The driver cannot see drawing, so its end is inferred. It is the end of the main thread pass that
handles the key if that pass executes at least 40 M instructions, and of the next pass otherwise.
The next pass counted for 949 of the 3,792 keys. It always executed at least 41 M instructions and
started within 13 ms, so it was never too small to draw. On main another long pass often follows a
key that is already drawn. It does not count, which favours main. Highlighting starts at least
20 ms after the pass that handles the key and is not included, except in Search on main: there the
main thread stays busy for so long that highlighting can fall into the counted pass.

- **File:** six keys 150 ms apart, then a pause of 2.6 s in which the app counts words and
  autosaves. No folder is open.
- **Folder:** the same with the folder open, so every autosave also makes the app read it again.
- **Search:** the same after searching the folder for `title: 第 8`, which matches 11 posts, and
  going back to the file list. The search runs again after every autosave.
- **Large:** the file workload in the 1 MB document.
- **Zhuyin:** pairs of phrases composed key by key and committed, then a pause of 1.8 s.
- **Steady:** 60 keys 150 ms apart, without a pause.
- **Control:** the file workload on main twice, the second time with its autosave postponed.

The first burst, the first pair and the first five keys of each launch are not counted.

## Results

Milliseconds until the key is drawn, as median / p95 / max. The change is the median difference
between neighbouring launches, with its range. The last two columns count the keys that took at
least 16 ms and at least 33.3 ms.

### Folder: 12 launches, load 15.3–29.8

| Key | main | PR | Change | Pairs slower | main ≥16 / ≥33.3 | PR ≥16 / ≥33.3 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| First key after an autosave | 44.5 / 55.2 / 55.9 | 18.8 / 21.6 / 22.7 | −24.9 (−27.5 to −22.5) | 0 of 6 | 24 / 22 of 24 | 24 / 0 of 24 |
| Second and third key | 8.5 / 12.2 / 13.6 | 11.9 / 14.8 / 15.7 | +3.4 (+2.3 to +5.7) | 6 of 6 | 0 / 0 of 48 | 0 / 0 of 48 |
| Fourth to sixth key | 12.2 / 14.7 / 15.6 | 12.2 / 15.8 / 17.4 | +0.2 (−1.4 to +0.7) | 4 of 6 | 0 / 0 of 72 | 2 / 0 of 72 |
| Six keys of a burst, added up | 98.1 / 108.2 / 113.1 | 78.9 / 89.5 / 92.0 | −17.4 (−23.1 to −15.0) | 0 of 6 | – | – |
| All keys, change of the mean | 11.8 / 45.9 / 55.9 | 12.5 / 19.2 / 22.7 | −3.0 (−3.5 to −2.5) | 0 of 6 | 24 / 22 of 144 | 26 / 0 of 144 |

### File: 12 launches, load 16.4–101.0

| Key | main | PR | Change | Pairs slower | main ≥16 / ≥33.3 | PR ≥16 / ≥33.3 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| First key after an autosave | 41.0 / 45.5 / 46.2 | 19.2 / 21.7 / 23.5 | −21.0 (−23.2 to −16.2) | 0 of 6 | 36 / 29 of 36 | 34 / 0 of 36 |
| Second and third key | 8.7 / 13.1 / 13.9 | 12.1 / 15.0 / 17.7 | +3.6 (+1.7 to +5.1) | 6 of 6 | 0 / 0 of 72 | 3 / 0 of 72 |
| Fourth to sixth key | 11.7 / 14.8 / 16.9 | 12.8 / 16.9 / 18.3 | +0.5 (−0.5 to +2.3) | 3 of 6 | 2 / 0 of 108 | 9 / 0 of 108 |
| Six keys of a burst, added up | 93.4 / 102.9 / 104.5 | 81.1 / 91.4 / 101.2 | −12.3 (−15.5 to −4.6) | 0 of 6 | – | – |
| All keys, change of the mean | 11.4 / 42.1 / 46.2 | 13.1 / 20.4 / 23.5 | −2.1 (−2.3 to −0.9) | 0 of 6 | 38 / 29 of 216 | 46 / 0 of 216 |

### Search: 8 launches, load 8.1–13.7

| Key | main | PR | Change | Pairs slower | main ≥16 / ≥33.3 | PR ≥16 / ≥33.3 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| First key after an autosave | 139.1 / 1187.6 / 1187.6 | 19.4 / 21.8 / 21.8 | −112.2 (−186.8 to −57.6) | 0 of 4 | 16 / 15 of 16 | 15 / 0 of 16 |
| Second and third key | 118.9 / 887.6 / 1037.6 | 11.1 / 13.8 / 13.9 | −116.6 (−172.6 to −80.5) | 0 of 4 | 32 / 31 of 32 | 0 / 0 of 32 |
| Fourth to sixth key | 124.7 / 585.9 / 737.6 | 11.4 / 14.7 / 16.8 | −114.9 (−127.3 to −106.5) | 0 of 4 | 48 / 47 of 48 | 1 / 0 of 48 |
| Six keys of a burst, added up | 795.1 / 4876.1 / 4876.1 | 76.3 / 86.2 / 86.2 | −742.5 (−955.9 to −603.9) | 0 of 4 | – | – |
| All keys, change of the mean | 123.9 / 587.6 / 1187.6 | 11.7 / 19.8 / 21.8 | −137.0 (−300.7 to −114.1) | 0 of 4 | 96 / 93 of 96 | 16 / 0 of 96 |

### Large: 8 launches, load 12.1–110.4

| Key | main | PR | Change | Pairs slower | main ≥16 / ≥33.3 | PR ≥16 / ≥33.3 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| First key after an autosave | 43.1 / 56.8 / 56.8 | 19.1 / 23.2 / 23.2 | −22.6 (−25.3 to −16.8) | 0 of 4 | 16 / 12 of 16 | 16 / 0 of 16 |
| Second and third key | 9.1 / 12.4 / 14.3 | 12.9 / 17.0 / 17.5 | +3.9 (+1.7 to +4.7) | 4 of 4 | 0 / 0 of 32 | 6 / 0 of 32 |
| Fourth to sixth key | 12.7 / 16.8 / 22.6 | 12.5 / 14.6 / 17.3 | −0.7 (−2.3 to +0.8) | 2 of 4 | 3 / 0 of 48 | 1 / 0 of 48 |
| Six keys of a burst, added up | 98.8 / 116.8 / 116.8 | 83.2 / 91.3 / 91.3 | −15.2 (−18.6 to −10.6) | 0 of 4 | – | – |
| All keys, change of the mean | 11.9 / 46.2 / 56.8 | 13.0 / 20.8 / 23.2 | −2.8 (−3.2 to −2.2) | 0 of 4 | 19 / 12 of 96 | 23 / 0 of 96 |

### Zhuyin: 12 launches, load 7.0–63.2

| Key | main | PR | Change | Pairs slower | main ≥16 / ≥33.3 | PR ≥16 / ≥33.3 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| First key of a phrase | 26.3 / 33.8 / 34.9 | 13.3 / 18.6 / 18.6 | −11.5 (−15.1 to −6.9) | 0 of 6 | 31 / 3 of 36 | 3 / 0 of 36 |
| Second and third key, phrase after a pause | 13.1 / 18.3 / 18.6 | 12.3 / 16.2 / 18.0 | −0.8 (−1.6 to +1.8) | 1 of 6 | 2 / 0 of 36 | 2 / 0 of 36 |
| Second key, phrase right after a commit | 23.5 / 45.7 / 45.7 | 16.8 / 21.0 / 21.0 | −8.7 (−21.2 to +6.2) | 3 of 6 | 9 / 8 of 18 | 10 / 0 of 18 |
| Third key, phrase right after a commit | 9.4 / 17.5 / 17.5 | 12.1 / 15.6 / 15.6 | +2.4 (−0.1 to +3.9) | 5 of 6 | 1 / 0 of 18 | 0 / 0 of 18 |
| Later composing keys | 12.6 / 16.5 / 29.7 | 12.5 / 16.8 / 27.0 | −0.3 (−0.8 to +0.9) | 2 of 6 | 38 / 0 of 624 | 45 / 0 of 624 |
| Commit after an autosave | 39.2 / 43.2 / 43.2 | 19.0 / 22.9 / 22.9 | −19.6 (−23.0 to −9.7) | 0 of 6 | 18 / 14 of 18 | 16 / 0 of 18 |
| Commit | 28.9 / 34.4 / 34.4 | 12.5 / 17.6 / 17.6 | −15.9 (−18.2 to −10.3) | 0 of 6 | 17 / 1 of 18 | 2 / 0 of 18 |
| Whole phrase after a pause, added up | 325.4 / 359.0 / 359.0 | 288.2 / 324.9 / 324.9 | −17.7 (−68.6 to −11.6) | 0 of 6 | – | – |
| Whole phrase right after a commit, added up | 321.7 / 358.9 / 358.9 | 274.9 / 334.4 / 334.4 | −38.6 (−51.6 to −3.7) | 0 of 6 | – | – |
| All keys, change of the mean | 12.9 / 29.8 / 45.7 | 12.6 / 18.0 / 27.0 | −1.8 (−1.9 to −0.5) | 0 of 6 | 116 / 26 of 768 | 78 / 0 of 768 |

### Steady: 12 launches, load 7.4–25.4

| Key | main | PR | Change | Pairs slower | main ≥16 / ≥33.3 | PR ≥16 / ≥33.3 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Every key | 11.8 / 16.6 / 18.1 | 12.0 / 15.7 / 18.5 | +0.2 (−1.0 to +1.3) | 4 of 6 | 26 / 0 of 360 | 14 / 0 of 360 |
| All keys, change of the mean | 11.8 / 16.6 / 18.1 | 12.0 / 15.7 / 18.5 | −0.1 (−1.1 to +0.9) | 3 of 6 | 26 / 0 of 360 | 14 / 0 of 360 |

### Control: 12 launches, load 13.6–57.9

| Key | main | main, autosave postponed | Change | Pairs slower | main ≥16 / ≥33.3 | postponed ≥16 / ≥33.3 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| First key after a pause | 38.8 / 43.9 / 47.5 | 12.6 / 14.6 / 15.0 | −25.2 (−28.6 to −15.1) | 0 of 6 | 36 / 25 of 36 | 0 / 0 of 36 |
| Second and third key | 8.5 / 14.1 / 15.4 | 11.9 / 14.8 / 18.1 | +3.7 (+2.5 to +4.3) | 6 of 6 | 0 / 0 of 72 | 3 / 0 of 72 |
| Fourth to sixth key | 11.5 / 14.2 / 14.7 | 12.1 / 14.4 / 17.3 | +0.6 (−1.3 to +2.3) | 5 of 6 | 0 / 0 of 108 | 1 / 0 of 108 |
| Six keys of a burst, added up | 90.8 / 104.1 / 104.9 | 71.9 / 82.2 / 83.6 | −18.2 (−21.5 to −13.2) | 0 of 6 | – | – |
| All keys, change of the mean | 11.3 / 40.3 / 47.5 | 12.1 / 14.7 / 18.1 | −2.7 (−3.8 to −2.1) | 0 of 6 | 36 / 25 of 216 | 4 / 0 of 216 |

Folder, File and Large together have 456 keys. Those of 33.3 ms or more fell from 63 to none.
Those of 16 ms or more rose from 81 to 95: the first key after a save still takes that long in
both builds (76 and 74 of 76), and of the other 380 keys 21 did instead of 5.

## Why the second and third key are slower

Both builds execute the same instructions for these keys: 47.6 M on main and 47.8 M in the PR in
the File workload. The PR needs more CPU time for them, 11.4 ms instead of 8.0 ms, for two reasons
of about equal weight. The main thread runs at a lower rate, 2.54 M cycles per ms of its CPU time
instead of 3.13 M, and the same instructions take more cycles, 28.7 M instead of 24.0 M. On main
these keys come right after the stall, which fits a CPU clock that is still high and caches that
are still warm. Neither was measured directly.

These keys now take as long as any other key: 11.9, 12.1 and 12.9 ms in Folder, File and Large,
against 12.2, 12.8 and 12.5 ms for the three keys after them and 12.0 ms in Steady.

Zhuyin phrases typed after a pause do not show the cost: their second and third key take 12.3 ms
against 13.1 ms on main. In a phrase typed right after a commit the third key does: 12.1 ms against
9.4 ms, for the same 50 M instructions at 2.59 instead of 3.00 M cycles per ms. That is only 18 keys
per build. Four of the six pairs are 1.9 to 3.9 ms slower and two are equal within 0.1 ms, so the
size of the cost is uncertain. The second key of such a phrase met a stall on main 8 times out of
18; against main it was 3 to 6 ms slower in three pairs and about 21 ms faster in the other three.
The whole phrase, its commit included, is faster in all six pairs.

The control shows the same without any change to the code. With its autosave postponed, main has
no stall, and its second and third key take 3.7 ms longer: 48.0 M instructions either way, at
2.60 instead of 3.24 M cycles per ms and with 28.6 M instead of 24.0 M cycles. The cost comes from
the missing stall, not from the new way of publishing.

Instructions and cycles are counted for the whole process, so they include a little work of
other threads.

## Limits

- The keyboard, the input method's own process and the display are not in the numbers.
- The window was invisible and never took the focus, so that the person at the Mac could go on
  working. The process had the scheduling role of a frontmost app.
- No preview was open, no Find query was set and no heading was edited. The last two updated the
  whole window in both builds. PR #417 has since stopped that for a query behind a closed Find bar.
- One Mac, in use. Neighbouring launches are compared because the load changed over the run.

## Reproduce

The scripts and the output of every launch are in
[`docs/evidence/2026-12-24-window-update-scope`](../evidence/2026-12-24-window-update-scope).
Run this at the root of a checkout that has this record. `../main` and `../pr` are two more
checkouts, of the two measured commits. The builds are signed under their own bundle identifier
and use an empty home folder, so an installed Plainsong keeps its settings. Close it first: the
driver does not start beside another Plainsong.

~~~sh
evidence=docs/evidence/2026-12-24-window-update-scope; work=$(mktemp -d)
python3 $evidence/make-fixture.py "$work"; cp Fixtures/large-1mb.md "$work/large.md"
clang -dynamiclib -fobjc-arc -O2 -mmacosx-version-min=14.0 -framework AppKit \
  -o "$work/typing-driver.dylib" $evidence/typing-driver.m
$evidence/build-release.sh ../main "$work" main && $evidence/build-release.sh ../pr "$work" branch
for job in folder:3 file:3 zhuyin:3 search:2 steady:3 large:2 control:3; do
  $evidence/run-typing.sh "$work" ${job%:*} ${job#*:}
done
python3 $evidence/analyze.py "$work/out"
~~~

To analyse the archived launches instead: `tar -xzf $evidence/samples.tar.gz -C "$work"` and the
last command.
