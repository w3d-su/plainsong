# Typing around the folder read that follows a save

- Date: 2026-12-24 (UTC+8)
- Commit: *before* is main `e71abc34` merged with PR #413 at `343b282e`. *After* is the same with
  `47b872fc` merged on top. That second merge conflicts in one comment and in one line of a test
  support file. Later commits of this change touch only comments, tests and documents.
- Environment: Apple M1 Pro (6 performance and 2 efficiency cores), 16 GB, macOS 27.0 (26A428),
  Xcode 27.0 (27A5194q), arm64 Release, AC power. The Mac was in use: the one-minute load
  average was 7 to 74 at the launches.
- Fixture: a generated 20 KB Chinese post in a generated folder of 200 such posts and 212 images.
- Procedure: 40 launches in the order before, after, after, before. Commands below.
- Result: the main thread is busy for 10 ms instead of 35 ms when a folder read ends. That
  matters only for a key typed at that moment, about 1.4 s after the last one: with the keys
  aimed there, 27 of 168 took at least 33.3 ms before and none after. **After a pause of 1.3 to
  2 s the third key takes longer: 2.2 ms where the keys were aimed at that moment, 0.7 ms with
  the pauses spread out. The second key takes 0.1 and 0.4 ms longer.** That falls under
  [§12](../../project-reference.md), which rejects a pull request that slows typing. The owner
  has not decided on this cost. Physical key-to-screen latency was not measured, so **the release
  typing gate stays open**.

The [decision](../decisions/2026-12-24-publish-the-file-tree-on-its-own.md) describes the change.
It is measured on top of #413 because on main alone a folder read still updates the window once
when it starts. The two updates of main were not timed separately.

## What was typed and timed

The driver and the way a key is timed are those of the
[record for #413](https://github.com/w3d-su/plainsong/blob/343b282e/docs/perf/2026-12-24-window-update-scope.md):
a key's time runs from the moment it is posted until the main thread has drawn the character,
including the wait for a busy main thread. The end of drawing is inferred, not seen, from two
counts for each pass of the main thread:

- A pass that draws a key executes at least 40 M instructions.
- Instructions are counted for the whole process, so other threads that read the folder can fill a
  short pass. The pass must therefore also use 8.75 ms of main thread CPU time if it handles a
  first key, and 5 ms otherwise.

The first pass that meets both draws the key. For 563 of 2,616 keys that was not the pass that
handled the key but a later one, and no pass on the way there started more than 4.4 ms after the
one before it. The record for #413 used only the first count, so its numbers and these should not
be compared key by key.

An autosave starts 1 s after the last key. Of the 427 passes that ended a folder read during a
pause, 414 were over 1.34 to 1.47 s after the last key, and the latest after 1.72 s. In Aimed and
Spread some reads ended only when the next burst had begun, up to 1.9 s after the last key.

- **Aimed:** bursts of three keys 150 ms apart, with pauses of 1.35 to 1.41 s, so that many first
  keys arrive just when the folder read ends.
- **Spread:** the same with 13 different pauses from 1.3 to 2.0 s.
- **Long pause:** bursts of six keys with pauses of 2.6 s. The folder read is over by then.
- **Steady:** 60 keys 150 ms apart, without a pause, so without a save.

The first burst of each launch and the first five steady keys are not counted.

## Results

Milliseconds until the key is drawn, as median / p95 / max. The change is the median difference
between neighbouring launches, with its range. The last two columns count the keys that took at
least 16 ms and at least 33.3 ms.

### Aimed: 12 launches, load 6.8–28.3

| Key | before | after | Change | Pairs slower | before ≥16 / ≥33.3 | after ≥16 / ≥33.3 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| First key after an autosave | 17.8 / 45.0 / 50.1 | 14.2 / 21.5 / 27.2 | −3.5 (−6.3 to −2.9) | 0 of 6 | 102 / 27 of 168 | 54 / 0 of 168 |
| Second key | 8.2 / 11.2 / 15.1 | 8.4 / 11.7 / 15.6 | +0.1 (−0.4 to +0.6) | 4 of 6 | 0 / 0 of 168 | 0 / 0 of 168 |
| Third key | 8.3 / 13.8 / 80.7 | 10.3 / 14.9 / 18.6 | +2.2 (+1.2 to +2.5) | 6 of 6 | 5 / 1 of 168 | 4 / 0 of 168 |
| Second and third key together | 8.2 / 12.6 / 80.7 | 8.9 / 14.1 / 18.6 | +0.7 (+0.1 to +1.0) | 6 of 6 | 5 / 1 of 336 | 4 / 0 of 336 |
| Three keys of a burst, added up | 36.6 / 61.5 / 107.1 | 34.3 / 42.1 / 47.5 | −3.0 (−4.1 to +1.0) | 1 of 6 | – | – |
| All keys, change of the mean | 9.3 / 36.0 / 80.7 | 10.9 / 18.6 / 27.2 | −1.7 (−2.8 to −1.0) | 0 of 6 | 107 / 28 of 504 | 58 / 0 of 504 |

Of the 168 first keys, 62 waited more than 5 ms for the main thread before, and up to 36.8 ms.
After, 6 did, and up to 10.3 ms.

The third key of 80.7 ms waited 52.2 ms for the main thread, but not for the update that this
change removes: that folder read was unusually late, and its update came 0.2 s after the key. What
the key waited for was not looked for. The next slowest third key before took 29.9 ms.

### Spread: 12 launches, load 8.2–26.6

| Key | before | after | Change | Pairs slower | before ≥16 / ≥33.3 | after ≥16 / ≥33.3 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| First key after an autosave | 17.5 / 25.7 / 53.3 | 17.3 / 22.2 / 28.4 | −0.1 (−0.7 to +1.0) | 3 of 6 | 100 / 5 of 156 | 106 / 0 of 156 |
| Second key | 10.3 / 15.2 / 19.8 | 10.9 / 15.5 / 20.2 | +0.4 (−0.9 to +1.5) | 4 of 6 | 3 / 0 of 156 | 7 / 0 of 156 |
| Third key | 11.5 / 16.4 / 25.9 | 11.9 / 16.3 / 19.0 | +0.7 (−0.3 to +1.0) | 5 of 6 | 12 / 0 of 156 | 11 / 0 of 156 |
| Second and third key together | 11.0 / 15.8 / 25.9 | 11.6 / 16.1 / 20.2 | +0.6 (+0.2 to +1.1) | 6 of 6 | 15 / 0 of 312 | 18 / 0 of 312 |
| Three keys of a burst, added up | 40.8 / 52.5 / 73.1 | 40.8 / 48.7 / 54.7 | +1.2 (−3.6 to +3.0) | 4 of 6 | – | – |
| All keys, change of the mean | 12.8 / 21.6 / 53.3 | 13.0 / 20.2 / 28.4 | −0.1 (−0.7 to +0.6) | 1 of 6 | 115 / 5 of 468 | 124 / 0 of 468 |

Here 8 of 156 first keys waited more than 5 ms before, and up to 40.6 ms. After, one did, for
7.1 ms. The typical first key is not faster.

### Long pause: 8 launches, load 8.8–73.5

| Key | before | after | Change | Pairs slower | before ≥16 / ≥33.3 | after ≥16 / ≥33.3 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| First key after an autosave | 18.5 / 22.9 / 22.9 | 17.7 / 21.5 / 21.5 | −0.8 (−1.3 to −0.5) | 0 of 4 | 15 / 0 of 16 | 11 / 0 of 16 |
| Second key | 11.0 / 15.8 / 15.8 | 12.0 / 16.2 / 16.2 | +0.4 (−0.4 to +5.4) | 3 of 4 | 0 / 0 of 16 | 1 / 0 of 16 |
| Third key | 12.1 / 15.1 / 15.1 | 12.2 / 14.6 / 14.6 | −0.4 (−1.3 to +0.7) | 1 of 4 | 0 / 0 of 16 | 0 / 0 of 16 |
| Second and third key together | 11.4 / 15.1 / 15.8 | 12.2 / 15.9 / 16.2 | +0.3 (−0.5 to +1.9) | 2 of 4 | 0 / 0 of 32 | 1 / 0 of 32 |
| Fourth to sixth key | 11.8 / 16.3 / 18.1 | 11.9 / 15.2 / 17.4 | −0.1 (−1.3 to +0.5) | 1 of 4 | 4 / 0 of 48 | 2 / 0 of 48 |
| Six keys of a burst, added up | 78.8 / 87.9 / 87.9 | 78.4 / 84.7 / 84.7 | −0.8 (−4.3 to +0.6) | 2 of 4 | – | – |
| All keys, change of the mean | 12.1 / 19.1 / 22.9 | 12.3 / 18.9 / 21.5 | −0.1 (−0.7 to 0.0) | 1 of 4 | 19 / 0 of 96 | 14 / 0 of 96 |

### Steady: 8 launches, load 13.5–24.1

| Key | before | after | Change | Pairs slower | before ≥16 / ≥33.3 | after ≥16 / ≥33.3 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Every key | 12.0 / 15.8 / 19.7 | 12.3 / 16.7 / 20.7 | −0.1 (−0.7 to +1.5) | 2 of 4 | 11 / 0 of 240 | 14 / 0 of 240 |
| All keys, change of the mean | 12.0 / 15.8 / 19.7 | 12.3 / 16.7 / 20.7 | +0.1 (−0.4 to +1.0) | 2 of 4 | 11 / 0 of 240 | 14 / 0 of 240 |

### The main thread between bursts

The pass that ends a folder read, as median / p95 / max in ms. It is the longest pass that starts
1.2 s or more after the last key, if it takes more than 8 ms.

| Workload | before | after |
| --- | ---: | ---: |
| Aimed | 33.3 / 38.3 / 40.8 of 55 | 9.6 / 11.9 / 12.8 of 77 |
| Spread | 35.4 / 38.1 / 40.8 of 127 | 10.0 / 12.5 / 12.9 of 117 |
| Long pause | 34.2 / 37.8 / 37.8 of 16 | 10.4 / 12.7 / 12.7 of 13 |

The longest time the main thread was busy at once, from 150 ms after the last key of a burst until
the next key. This includes the autosave itself, which takes about 12 ms.

| Workload | before | after | Pauses with 16 ms or more | CPU per launch |
| --- | ---: | ---: | ---: | ---: |
| Spread | 34.0 / 38.1 / 40.8 | 12.2 / 16.4 / 18.9 | 127 → 9 of 156 | 1,384 → 867 ms |
| Long pause | 34.2 / 37.8 / 37.8 | 12.4 / 14.2 / 14.2 | 16 → 0 of 16 | 303 → 180 ms |

In Aimed the next key often comes before the folder read ends, so its pauses are left out here.

## Why the second and third key are slower

Both builds execute the same instructions for these keys, 46.3 to 46.6 M. What changes is how fast
they run:

- **Aimed, third key:** 2.95 M cycles per ms of CPU time instead of 3.40 M, so a slower clock.
- **Spread, both keys:** 2 to 4% more cycles for the same work, at a clock up to 3% slower.

This fits what a control without any code change showed for #413: right after a stall the CPU still
runs fast and its caches are warm, and without the stall that is gone. The control was not
repeated here, and neither the caches nor the kind of core was recorded, so for this change it is
the likely reason, not a proven one. Long pause and Steady, which have no stall shortly before the
keys, show no clear change.

## Limits

- The keyboard, the input method's own process and the display are not in the numbers. Only plain
  keys were timed, not Zhuyin composition.
- The window was invisible and never took the focus, so that the person at the Mac could go on
  working. The process had the scheduling role of a frontmost app.
- No preview was open, no search was set, and only the file list was shown in the sidebar.
- One folder of about 410 files and one Mac, in use. The time of a folder read depends on both.
- Main alone, without #413, was not timed.

## Reproduce

The scripts and the output of every launch are in
[`docs/evidence/2026-12-24-file-tree-updates`](../evidence/2026-12-24-file-tree-updates). Run
this at the root of a checkout that has this record. `../before` and `../after` are two more
checkouts, of the two merges named above. Either side of the conflict in `App/AppState.swift`
gives the same app, because only a comment differs. In the scripts, `sweep` is Spread and
`folder` is Long pause. The builds are signed under their own bundle identifier and use an empty
home folder, so an installed Plainsong keeps its settings. Close it first: the driver does not
start beside another Plainsong.

~~~sh
evidence=docs/evidence/2026-12-24-file-tree-updates; work=$(mktemp -d)
python3 $evidence/make-fixture.py "$work"
clang -dynamiclib -fobjc-arc -O2 -mmacosx-version-min=14.0 -framework AppKit \
  -o "$work/typing-driver.dylib" $evidence/typing-driver.m
$evidence/build-release.sh ../before "$work" before && $evidence/build-release.sh ../after "$work" after
for job in sweep:1 aimed:2 sweep:2 folder:2 steady:2 aimed:1; do
  $evidence/run-typing.sh "$work" ${job%:*} ${job#*:}
done
python3 $evidence/analyze.py "$work/out"
~~~

To analyse the archived launches instead: `tar -xzf $evidence/samples.tar.gz -C "$work"` and the
last command. `analyze.py` counts only complete pairs. It names every launch that did not finish,
has no partner or is missing before the last file of its workload, and then ends with status 1.
It cannot see launches missing after that file or a workload without any file, so compare the
headings and their counts with four launches per round: 12 for `sweep` and `aimed`, 8 for `folder`
and `steady`.
