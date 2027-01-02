# The compressed overhaul merged with main, against main

- Date: 2026-12-30 (UTC+8)
- Commit: main `5035b565`, and `phase3-top-tier-overhaul` at `a42d5056` merged with it. The merge was
  an uncommitted working tree when it was measured.
- Environment: Apple M1 Pro, 16 GB, macOS 27.0 (26A428), arm64. The Mac was in use (one-minute load
  10.8 to 15.3) and its screen was unlocked.
- Build: Debug configuration with `SWIFT_OPTIMIZATION_LEVEL=-O`, `SWIFT_COMPILATION_MODE=wholemodule`
  and `GCC_OPTIMIZATION_LEVEL=s`, the same for both. `AppTests` uses members that exist only under
  `DEBUG`, so the merged test bundles do not build in the Release configuration.
- Procedure: all of `PerformanceTests`, three runs of each version in the order merged, main, main,
  merged, merged, main. All six runs passed 42 of 42 tests that ran. Opening from the sidebar was then
  repeated 36 times per version in alternating groups of 12.
- Result: searching a folder is about 9 times as fast, and Markdown preview and visible highlighting
  are 2 to 4 times as fast. Opening a file directly is unchanged. **Opening from the sidebar and the
  first MDX preview after Markdown are slower.** These runs do not measure the time from a physical key
  to the screen, so **the release typing gate stays open**.

## Results

Median of three runs in milliseconds, with the range. The ratio is main divided by merged. The four
search rows of the merged version were measured again, alone, after its byte filter changed (below), so
those runs did not alternate with main.

| Workload | Merged | Main | Ratio |
|---|---:|---:|---:|
| Search 2,000 files | 38.00 (37.46–38.04) | 359.66 (358.52–401.52) | 9.46 |
| Search one 512 KB file | 0.96 (0.95–1.01) | 5.24 (5.22–5.76) | 5.45 |
| Search one 512 KB Chinese file, smart case | 9.57 (9.44–9.67) | 25.52 (25.35–26.11) | 2.67 |
| Whole-word search with only rejected matches, Unicode | 24.21 (24.04–29.74) | 619.44 (612.15–625.22) | 25.59 |
| First preview of 100 KB Markdown | 29.83 (27.76–34.73) | 106.59 (98.27–121.77) | 3.57 |
| Later preview updates of it, median | 3.43 (1.69–3.81) | 6.30 (5.21–7.04) | 1.84 |
| Highlight the visible part of 1 MB, maximum | 5.69 (5.56–5.82) | 11.38 (10.86–11.94) | 2.00 |
| Find in 1 MB, many matches | 180.62 (176.15–180.90) | 234.35 (231.83–251.02) | 1.30 |
| Open 1 MB, display | 30.86 (29.60–30.94) | 31.21 (30.28–31.47) | 1.01 |
| Open 10 MB, display | 51.39 (51.35–54.28) | 52.00 (47.90–64.37) | 1.01 |
| Insert a character in 1 MB, hosted | 3.49 (3.42–4.26) | 5.25 (4.31–5.38) | 1.51 |
| First MDX preview, after Markdown previews | 82.80 (79.59–85.83) | 64.13 (62.65–68.86) | 0.77 |

Opening 1 MB from the sidebar, median of 36 with the middle half:

| File | Merged | Main | Ratio |
|---|---:|---:|---:|
| English | 49.7 (43.1–54.9) | 43.8 (40.7–58.1) | 0.88 |
| Chinese | 52.7 (48.5–57.0) | 47.4 (44.5–53.6) | 0.90 |

- **Opening from the sidebar:** the ranges overlap, but the merged median was higher in all three groups
  for both files. The cause is not known.
- **First MDX preview:** simple Markdown no longer runs through the full parser, so it no longer warms
  that parser up for MDX. Markdown and MDX first previews together take 113 ms instead of 171 ms. In a
  preview that shows MDX first there is no difference (101 and 103 ms).
- **Custom selection theme:** no conclusion. The test times one key per run. An earlier set of three runs
  had the merged version slower (3.73 and 2.62 ms) and this set has it faster (2.24 and 4.42 ms).

## Problems found in the merged code while measuring

All four passed the package tests.

- One key scheduled two or three highlight passes, because each of the text view's callbacks for one
  edit scheduled its own. Now only the callback that synchronizes the text does.
- Opening 10 MB took 78 ms instead of 58 ms in Debug: the line index copied the whole new text out of
  the storage before refusing it as too long. It now checks the length first.
- After opening a file, about ten visible lines at the bottom sometimes stayed plain until the next
  scroll or key: 3 of 16 runs, and 0 of 16 on main. The visible range was read before the first layout
  and nothing read it again. The text view now reports it after layout, and 40 of 40 runs pass.
  `VisibleHighlightCoverageTests` covers it. See the
  [decision](../decisions/2026-12-30-editor-schedules-its-own-highlights.md).

- One single Replace held the main thread for 31 ms instead of 1.1 ms in Debug. The search for the
  editor in the window's views was written as `subviews.lazy.compactMap(…).first`, which runs its
  closure twice for the subview that matches, so a recursive search doubled its cost at every level.
  Replace searched three times. It is a plain loop again and takes 1.9 ms. No performance test covers
  Replace; an occasional failure of a hosted test showed it. `testFindingTheEditorAsksEachViewOnce` and
  `testFindingAFindBarControlAsksEachViewOnce` now count the lookups.

- Search skipped files that it should have found. A byte filter spares decoding files without the query,
  but Foundation also matches ASCII digits with the digits of other scripts, so `0` missed a file that
  only has `二〇二四`. The filter now knows every number, from a table that is built once in about 6 ms.
  Asking for the Unicode property each time had made scanning 512 KB 2.6 to 10 ms slower.

## Commands

```
xcodebuild build-for-testing -project Plainsong.xcodeproj -scheme Plainsong -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -onlyUsePackageVersionsFromResolvedFile \
  -derivedDataPath <outside ~/Documents> ENABLE_TESTABILITY=YES ONLY_ACTIVE_ARCH=YES CODE_SIGN_IDENTITY=- \
  SWIFT_OPTIMIZATION_LEVEL=-O SWIFT_COMPILATION_MODE=wholemodule GCC_OPTIMIZATION_LEVEL=s \
  COMPILER_INDEX_STORE_ENABLE=NO -only-testing:PerformanceTests
xcodebuild test-without-building -xctestrun <products>/*.xctestrun \
  -destination 'platform=macOS,arch=arm64' -only-testing:PerformanceTests
```
