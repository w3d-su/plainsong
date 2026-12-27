# Typing beside a search in another window on the same folder

- Date: 2026-12-27 (UTC+8)
- Commits: `15f78114` (PR #246, search refresh in every window on the folder) against its parent
  `28f0c0cd`. Only `App/AppState+WorkspaceSearchTasks.swift` and `App/AppState+ExternalChanges.swift`
  differ between the two builds, and the test binary is the same.
- Environment: Apple M1 Pro, 16 GB, macOS 27.0 (26A428), Xcode 27.0 (27A5194q), arm64 Release, AC
  power. The Mac was in use: the one-minute load average was 9 to 101 at the launches.
- Fixture: a folder with `Fixtures/large-1mb.md` and 200 generated notes, open in two windows. The
  keys go into the large document in the first window. Autosave is set to its longest interval.
- Procedure: three pairs of launches, in the order before/after, after/before, before/after. Four
  pairs were planned. The fourth did not start because the disk was too full, so nothing was left
  out after reading results. One short trial per build came first and is not counted. It showed the
  slower key, and the longer pauses and the main thread table were added to the probe after it.
- Result: **a key that lands on the refresh of another window's search is slower.** The slowest of
  eight such keys goes from 11 to 34 ms, as slow as it already is with a search in the window itself
  (30 ms before, 36 ms after). With a search in both windows it goes from 33 to 48 ms. **Continuous
  typing does not change**, because no refresh starts between keys. The owner has not decided yet
  whether to accept this cost under [§12](../../project-reference.md), which rejects a pull request
  that slows typing.

The [decision](../decisions/2026-12-27-edits-refresh-search-in-every-window-on-the-folder.md)
describes the change.

## What was typed and timed

An edit restarts a 500 ms wait, and the refresh runs when the wait ends. Each round types 20 keys
60 ms apart, then single keys after pauses of 505, 530, 570 and 650 ms, twice each. The 505 ms key
is the worst case: it is timed to land on the refresh. A key's time runs from the insert until the
window has laid out and drawn, on the main thread. It leaves out any wait before the insert: the
probe's key starts only once the main thread is free, while a real key would wait for it. Then the
probe types nothing for 900 ms and asks the main thread for a turn every millisecond, which shows how
long the refresh keeps it busy.

Each launch has four recorded rounds of five cases: no search, a search in the window with the keys
(`needle`, 40 matches in 40 files), the same search in the other window, a search in the other
window for a word that is also on 1,275 lines of the typed document (`editor`), and `needle` in both.

## Load

The one-minute load average at the start of each launch:

| Pair | Order | Before | After |
| --- | --- | ---: | ---: |
| 1 | before, after | 101.2 | 100.4 |
| 2 | after, before | 12.0 | 24.1 |
| 3 | before, after | 9.4 | 35.0 |

In pairs 2 and 3 the changed build ran under the higher load. That does not explain the slower key.
The case without a search is the control, and it shows no difference: its median key after 505 ms is
7.0 ms before and 6.9 ms after, and its longest main thread wait 10.5 and 9.5 ms. Pair 1 ran
both builds at the same load and shows the slowdown too: with a search in the other window, its
slowest key goes from 15.2 to 34.3 ms and its longest wait from 10.7 to 28.1 ms.

## Results

Milliseconds, as the median of the three launches. The change is the median difference within a
pair, with its range.

### The slowest of eight keys after a 505 ms pause

| Search in | Before | After | Change |
| --- | ---: | ---: | ---: |
| No window | 8.0 | 9.4 | +1.4 (−74.9 to +5.5) |
| The window with the keys | 30.0 | 35.6 | 0.0 (−7.0 to +6.7) |
| The other window | 10.9 | 34.3 | **+19.1 (+16.9 to +25.6)** |
| The other window, many matches | 8.1 | 17.9 | **+10.8 (+9.3 to +12.4)** |
| Both windows | 32.9 | 47.9 | **+16.5 (+11.9 to +19.7)** |

Most keys at this pause miss the refresh. The median key goes from 6.9 to 7.8 ms with a search in the
other window, and from 8.0 to 23.1 ms with a search in both. With both, the refresh also reaches the
530 ms key: 6.6 to 17.8 ms. At 570 and 650 ms no case shows a difference beyond the scatter, but
these times leave out the wait before the insert, which the last table shows. The slowest single key
of all launches took 36.5 ms with a search in the other window and 54.1 ms with a search in both.

### Continuous typing, median key of 80

| Search in | Before | After | Change |
| --- | ---: | ---: | ---: |
| No window | 8.4 | 8.1 | −0.3 (−1.5 to +0.2) |
| The window with the keys | 8.4 | 8.6 | +0.2 (−0.2 to +0.4) |
| The other window | 8.3 | 8.4 | 0.0 (−1.2 to +0.3) |
| The other window, many matches | 8.3 | 8.0 | −0.2 (−0.8 to +0.1) |
| Both windows | 8.5 | 8.6 | +0.1 (0.0 to +1.3) |

The call that each edit makes takes 2.5 µs without a search instead of 0.4 µs, and 16 µs with a
search in the other window. That is too small to see in a key.

### The main thread during one refresh, without keys

| Search in | Longest wait, before | After | All waits over 4 ms, before | After |
| --- | ---: | ---: | ---: | ---: |
| The window with the keys | 27.2 | 28.4 | 450 | 447 |
| The other window | 10.7 | 28.2 | 24 | 443 |
| The other window, many matches | 10.5 | 15.9 | 29 | 316 |
| Both windows | 28.9 | 40.3 | 448 | 470 |

A refresh of the other window's search therefore costs what a refresh in the window itself costs
today. Starting it takes microseconds, so the time is spent while it runs and its results appear.
The waits over 4 ms add up to nearly half of the 900 ms, so a real key later in the refresh can be
delayed too, by at most the longest wait. No key was timed that way.

## Limits

- One Mac, in use, and three pairs. With eight keys per pause and launch, the slowest key is one key.
- XCTest hosts the windows, so they are not frontmost and macOS may run them at a lower priority. The
  keyboard, the input method and the display are not in the numbers.
- No preview was open, and Zhuyin was not typed.

## Reproduce

The probe and the numbers of every launch are in
[`docs/evidence/2026-12-27-shared-folder-search-typing`](../evidence/2026-12-27-shared-folder-search-typing).
Copy the probe into `PerformanceTests/`, build each commit and run it in turn:

~~~sh
make generate
xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$work/dd" ENABLE_TESTABILITY=YES \
  ONLY_ACTIVE_ARCH=YES ARCHS=arm64 build-for-testing
TEST_RUNNER_PROBE_ROUNDS=4 xcodebuild -xctestrun "$work"/dd/Build/Products/*.xctestrun \
  -destination 'platform=macOS,arch=arm64' \
  -only-testing:PerformanceTests/SharedFolderSearchTyping test-without-building
~~~
