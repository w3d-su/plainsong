# The overhaul after its audit, against main

- Date: 2026-12-31 (UTC+8)
- Commit: main `5035b565`, and the overhaul plus the audit's fixes, merged with main `46c02997`. The
  commits between the two change no app code. The new tree was uncommitted when it was measured. A later
  fix for iOS and the removal of unused code are not in the measured build.
- Environment: Apple M1 Pro, 16 GB, macOS 27.0, arm64. The Mac was in use, with a one-minute load of
  6.7 to 10.5.
- Build: Debug configuration with `-O` and whole-module compilation, as in the
  [previous comparison](2026-12-30-overhaul-merged-with-main.md).
- Procedure: all of `PerformanceTests`, three runs of each version in the order new, main, main, new,
  new, main. All six runs passed.
- Result: Find and the folder search gained the most, and the first preview is about three times as fast.
  Opening a file directly did not change. These runs do not measure the time from a physical key to the
  screen, so **the release typing gate stays open**.

## Results

Median of three runs in milliseconds, with the range. The ratio is main divided by new.

| Workload | New | Main | Ratio |
|---|---:|---:|---:|
| Find again in 1 MB, no match | 0.41 (0.40–0.44) | 159.00 (156.18–161.37) | 393 |
| Find again in 1 MB, one match | 2.16 (0.82–2.53) | 174.86 (174.56–177.27) | 81 |
| Find again in 1 MB, 10,000 matches | 3.53 (3.01–5.93) | 237.46 (226.94–239.92) | 67 |
| Search 2,000 files | 39.86 (38.50–40.00) | 342.50 (340.70–343.09) | 8.6 |
| Search one 512 KB file | 1.01 (0.96–1.02) | 4.85 (4.74–5.24) | 4.8 |
| Search one 512 KB Chinese file, smart case | 9.59 (9.43–9.68) | 24.73 (24.62–25.06) | 2.6 |
| Whole-word search with only rejected matches, Unicode | 24.52 (24.45–24.72) | 600.46 (593.64–602.21) | 24 |
| First preview of 100 KB Markdown | 30.60 (29.18–48.07) | 94.65 (94.47–97.08) | 3.1 |
| Later preview updates of it, median | 2.01 (1.52–4.24) | 4.94 (4.43–5.35) | 2.5 |
| First preview of 100 KB MDX, after Markdown previews | 21.91 (19.34–28.97) | 63.40 (61.30–68.30) | 2.9 |
| Preview update of MDX that does not parse, median | 15.24 (14.97–16.77) | 14.25 (14.14–15.25) | 0.94 |
| Highlight the visible part of 1 MB, maximum | 5.55 (5.55–5.70) | 10.90 (10.81–11.49) | 2.0 |
| Load 500 KB and paint the editor | 13.00 (12.86–14.71) | 31.91 (31.76–34.00) | 2.5 |
| Open 1 MB English, display | 30.43 (29.11–31.55) | 28.91 (27.96–31.89) | 0.95 |
| Open 10 MB English, display | 51.64 (50.42–51.83) | 50.63 (50.23–52.06) | 0.98 |
| Open 1 MB English from the sidebar, display | 67.21 (56.48–72.33) | 67.54 (58.03–73.79) | 1.00 |
| Open 1 MB Chinese from the sidebar, display | 53.02 (51.88–94.01) | 44.88 (43.48–52.78) | 0.85 |
| Insert a character in 1 MB, hosted | 2.01 (1.93–3.82) | 6.28 (5.56–6.59) | 3.1 |

- **Find again** is what an option toggle or a reopened bar does: the same pattern is searched once
  more. Main waits 150 ms first, and the new version does not. Typing a pattern keeps that wait in both.
- **MDX that does not parse:** the test calls this row "mdx 100KB update". It adds an HTML comment, which
  MDX does not allow, so both versions parse the whole document only to report the error. In Node both
  need about 14 ms for it. An edit that parses is in the MDX section below.
- **Opening from the sidebar** was about 12% slower in the previous comparison, with 36 runs. An earlier
  session on the same day had the Chinese file at 43.7 ms against 78.0 on main, the opposite of this
  table. Three runs are too few, and the question stays open.
- **Insert a character** is one key per run and scatters widely between sessions. It is not evidence for
  faster typing.

## The search of Find alone

Optimized build of the MarkdownCore sources, median of 41 searches, two rounds each.

| Text | New | Main | Ratio |
|---|---:|---:|---:|
| 1 MB English, 10,000 matches | 2.2 | 93–96 | 43 |
| 1 MB English, one match at the end | 0.33–0.34 | 8.8–9.1 | 27 |
| 800 KB Chinese, 9,000 matches | 13.6–13.8 | 162–166 | 12 |
| 800 KB Chinese, one match at the end | 11.1–11.2 | 37–39 | 3.4 |

Main also built a preview text for every match, which Find never shows.

## Link definitions in the preview

One link definition made main render the whole document on every edit. Render time in Node 24 without
the DOM, median of 25 edits in the middle of the document:

| Document | New | Main | Ratio |
|---|---:|---:|---:|
| 100 KB, one definition | 0.25 | 43.75 | 175 |
| 500 KB, one definition | 1.12 | 212.8 | 190 |

In 140,000 random renders no output differed from main's renderer, and 97% of them were rendered in
segments.

Footnotes did the same. They were changed last, after the `PerformanceTests` above:

| Document | Edit the text: new | main | Edit the last footnote: new | main |
|---|---:|---:|---:|---:|
| 100 KB, 1 footnote | 0.21 | 46.1 | 0.79 | 44.8 |
| 100 KB, 60 footnotes | 0.23 | 52.5 | 11.1 | 51.8 |
| 500 KB, 200 footnotes | 0.75 | 244.2 | 36.0 | 245.1 |

The first render takes 8 instead of 50 ms, 29 instead of 53 ms and 101 instead of 247 ms. In 252,000
random renders with footnotes and 272,000 others no output differed from main's whole render.

A document with thousands of definitions was slower than main until the final review and is faster now
(one run, median of 7 edits):

| Document | Edit a URL: new | main | Edit text: new | main |
|---|---:|---:|---:|---:|
| 405 KB, 2,000 definitions | 133 | 556 | 5.6 | 553 |
| 872 KB, 5,000 definitions | 409 | 1,705 | 7.8 | 1,867 |

## MDX in the preview

The fast path for simple Markdown also serves MDX now. It takes a text only when it has no braces, JSX,
imports or exports outside code, and everything else goes to the full parser. Render time in Node 24
without the DOM, two runs each. "Plain" is 100 KB of Markdown after an import and one component.

| Document | New | Main |
|---|---:|---:|
| Plain MDX, first render | 6.5–6.9 | 58.4–58.6 |
| Plain MDX, one edit in the middle | 0.22–0.25 | 2.57–2.77 |
| `kitchen-sink.mdx`, mostly JSX, first render | 14.5–15.8 | 12.3–13.1 |

**A document that is mostly JSX is about 2 ms slower the first time**, and it gains nothing. Before this
change the first MDX preview after Markdown was slower than on main (84 against 66 ms in the app).

A separate review compared 3.3 million texts with main's renderer. The fast path took 270,000 of them and
none differed. It never accepted a text that main rejects.

## Highlighting and editing commands

Measured last, on the packages alone: optimized builds of both trees, one keystroke and then the parse
of the visible 2,500 units, median of 50 keystrokes and three rounds. "With tables" also builds the
table layout. The load was 4 to 5.

| Document | New | Main | Ratio |
|---|---:|---:|---:|
| `project-reference.md` | 1.20 | 3.21 | 2.7 |
| The same, with tables | 2.39 | 3.82 | 1.6 |
| The same 20 times over | 5.73 | 7.30 | 1.3 |
| 300 KB of short paragraphs | 1.28 | 9.27 | 7.2 |
| 15 KB of Chinese without blank lines, folds | 4.0 | 5.8 | 1.4 |
| 15 KB of Chinese without blank lines, plain source | 3.7 | 3.2 | 0.88 |
| A nested list, its parent 15 KB above | 1.24 | 1.15 | 0.93 |
| The same, with tables | 1.99 | 1.66 | 0.83 |

- Paragraphs that did not change keep their inline parse, and table cells are no longer searched for
  inline markup that the grammar never puts there.
- **The two slower kinds pay for a fix.** Main starts to parse at the first visible line. A nested list item
  whose parent has scrolled away is then colored as code and loses its folds. The new version starts
  at a safe line above, at most 16,384 units up. In 718 real Markdown files with 24,851 viewports main
  colors 560 differently from a parse of the whole file and the new version 105. Of those, 84 are one
  README with a table longer than the limit.

Commands in a 1 MB document, called as the editor calls them, median of five rounds:

| Command | New | Main |
|---|---:|---:|
| Enter in a list | 0.31 | 3.22 |
| Tab in a list | 0.003 | 5.50 |
| Tab in a table | 0.32 | 2.79 |
| Bold | 0.001 | 2.77 |
| Offer emoji or snippets | 0.33 | 0.005 |

- Main copies the document for every command, and twice for Tab. The new editor hands over the
  copy that it already has. When it has none, a command takes about 2.7 ms as before.
- Tab in a table and the emoji list now read the document from its start, to leave a code fence alone.
  Main offers emoji in the first line of a fence, and moves between the cells of a table that is only
  an example in one.

## Measured again on 2027-01-01

After the last fixes: three more runs of each version in the same order, with a one-minute load of 9.7 to
15.5. Main was not rebuilt. `PerformanceTests` passed except for the memory check of the first run (below).

| Workload | New | Main | Ratio |
|---|---:|---:|---:|
| Search 2,000 files | 38.10 (37.99–40.27) | 340.14 (337.64–342.00) | 8.9 |
| Search 2,000 files, smart case | 37.70 (37.26–38.56) | 338.27 (337.38–339.28) | 9.0 |
| Search one 512 KB file | 0.96 (0.91–1.00) | 4.69 (4.59–5.24) | 4.9 |
| Find again in 1 MB, one match | 1.26 (1.03–2.36) | 175.54 (174.20–175.61) | 140 |
| First preview of 100 KB Markdown | 30.02 (29.45–31.52) | 92.07 (92.06–92.76) | 3.1 |
| First preview of 100 KB MDX, after Markdown previews | 19.86 (19.31–20.26) | 62.58 (60.72–64.65) | 3.2 |
| Load 500 KB and paint the editor | 13.00 (12.48–13.15) | 31.63 (30.61–32.46) | 2.4 |
| Open 1 MB English, display | 29.33 (28.60–29.41) | 28.47 (28.27–28.80) | 0.97 |

The later search fixes did not cost any speed: a bounded read window, files with accents and digits, and
the check of the root folder after every batch.

On 2027-01-02 the search got one more check: after each read it looks up the path again, as main does. Six
runs each of `0a467077` and `e1bc93c0`, in turns, with the same build settings and a one-minute load of 21
to 27. Median of the runs in milliseconds, with the range:

| Workload | Before the check | With the check |
|---|---:|---:|
| Search 2,000 files | 39.46 (38.31–47.40) | 40.33 (38.64–41.46) |
| Search 2,000 files, smart case | 38.83 (37.98–39.85) | 40.16 (39.14–40.74) |
| Search one 512 KB file | 0.96 (0.94–1.00) | 0.98 (0.87–1.07) |

The difference is about 1 ms for 2,000 files. The two builds also differ in other fixes of the same review.

**The first bracket after launch reads slower, brackets in general do not.** The budget test types one bracket
per launch, right after the first key in 1 MB. It reads 3.7 instead of 2.2 ms (medians of 20 and 19 launches),
while the key before it reads 3.5 instead of 6.3 ms. A temporary test then repeated two sequences of five keys
nine times per launch, in eight launches of each version by turns. In milliseconds, median of the launches:

| Keys in 1 MB, after a pause | New | Main |
|---|---:|---:|
| First key | 12.4 | 13.8 |
| `(` as the second key | 7.3 | 8.5 |
| A letter as the second key | 8.3 | 8.4 |
| `(` as the fourth key | 6.0 | 6.7 |

Of the 20 positions measured the new version was faster at 18 and within 3% at 2. The one-minute load was 7 to 29.

**Highlighting at the end of a 1 MB document** reads 32 ms in both versions, against 4 ms at the start. The
highlighter needs 1.2 to 1.8 ms of that. The result then waits 17 to 32 ms for the main thread. The test has just
moved a new view to the end, so this is probably the layout of that view. That was not traced further.

**The memory check can fail right after a build.** The first run after app tests of a Debug build and then an
optimized build measured 472 to 475 MB against the budget of 400, on main as well (475). All other runs
measured 362 to 374 MB for the new version and 353 to 374 for main. The cause is not known. Run the suite
twice after such a build.

## Commands

The `PerformanceTests` commands are those of the previous comparison, once per tree. Find alone was
timed with `EditorFindSession.search(in:query:)` in a small program built with `swiftc -O -wmo`.
