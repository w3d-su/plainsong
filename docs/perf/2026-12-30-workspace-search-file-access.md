# Workspace search over 2,000 files, with whole-path file access and a faster matcher

- Date: 2026-12-30 (UTC+8)
- Commit: main `5035b5659851ba841b5bf76f120bcc885185ad23` against the two commits this file lands
  with
- Environment: Apple M1 Pro, 16 GB, macOS 27.0 (26A428), Xcode 27.0 (27A5194q), arm64. The Mac was
  in use: the one-minute load average was 4.5 to 11.7.
- Fixture: the generated folders of `WorkspaceSearchPerformanceTests`, and three generated folders
  of 2,000 files of about 2 KB for the queries in the second table
- Procedure: below
- Result: a search over 2,000 files takes 70 ms instead of 340 ms in the performance tests, and
  2.6 to 5.5 times less time than before for the queries tried. Every test passed its budget. No
  typing or key-to-screen measurement was made.

The [decision](../decisions/2026-12-30-search-proves-a-whole-path-once.md) describes the change to
file access and what behaves differently. The matcher returns the same results as before.

## Performance tests

`WorkspaceSearchPerformanceTests`, built once from each commit with `-O` and whole-module
optimization in the Debug configuration, which keeps testability. Five rounds in the order main,
change, change, main, main, change and so on, each run a new process. Milliseconds: the median of
the five run medians, with their range. The last column is the median of the change divided by main
inside one round, with its range.

| Metric | main | change | ratio |
| --- | --- | --- | --- |
| 2,000 files | 340.4 (334.4–344.1) | 72.8 (68.4–99.2) | 0.21 (0.20–0.29) |
| 2,000 files, smart case | 340.3 (333.9–344.6) | 69.4 (69.1–72.5) | 0.21 (0.20–0.21) |
| One 512 KiB file | 4.70 (4.60–5.58) | 2.16 (2.02–2.30) | 0.44 (0.39–0.50) |
| One 512 KiB Chinese file, smart case | 24.6 (24.1–25.5) | 8.67 (8.55–8.75) | 0.35 (0.34–0.36) |
| Rejected whole words, ASCII suffix | 1.26 (1.22–1.41) | 1.11 (1.07–1.52) | 0.88 (0.82–1.22) |
| Rejected whole words, periodic Unicode | 590.6 (586.6–615.4) | 457.5 (454.5–459.9) | 0.77 (0.75–0.78) |
| Stopping after a cancel | 0.18 (0.17–0.19) | 0.14 (0.13–0.17) | 0.78 (0.69–1.00) |

Main measured against itself the same way differed by about 4% for 2,000 files, 2% for the Chinese
file and the periodic text, and 14 to 31% for the values below 5 ms. So the ASCII suffix and cancel
rows show no difference. The 99.2 ms is one run whose samples were 68.9, 179.2 and 99.2 ms.

## Other queries

A Release command line program that calls `WorkspaceSearchService` directly. Each cell shows the
medians of two runs of seven searches, in the order main, change, change, main.

| Folder and query | Files with a match | main | change |
| --- | --- | --- | --- |
| English, `absent phrase` | 0 | 313, 317 | 60, 59 |
| English, `plainsong-needle` | 500 | 317, 316 | 71, 71 |
| English, `平明歌` | 0 | 312, 309 | 56, 60 |
| English with some Chinese, `平明歌` | 500 | 333, 334 | 96, 95 |
| Chinese, `absent phrase` | 0 | 311, 312 | 91, 92 |
| Chinese, `平明歌` | 500 | 320, 320 | 124, 123 |
| Chinese, `3`, up to the limit of 10,000 matches | 414 | 515, 506 | 142, 142 |

On main nearly any query cost the same, because the time went into resolving, opening and proving
paths. What is left is mostly one open per file, which macOS checks for permission, and for Chinese
text Foundation's own search.

## Where it is slower

A search that stops at the first match of a large text with non-ASCII characters now copies that
text to UTF-16 first. With the match at the very start this adds about 0.8 ms per megabyte: the
first search of a new string takes 2.7 ms instead of 1.9 ms, and another search of the same string
0.8 ms instead of 0.01 ms. Only the iOS search asks for a single match, and its files are usually a
few kilobytes. While such a text is searched, the copy also takes two bytes for each UTF-16 unit.
