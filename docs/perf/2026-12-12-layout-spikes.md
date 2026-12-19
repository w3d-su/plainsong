# Limit text layout after syntax highlighting

- Date of measurement was December 12, 2026.
- The change is based on `109a5f0d16fb79661f11a60bd222cdedbbbf4d80`.
  Measurements compare the local P2 integration tree
  `d1a8765ca597edc30b5ede3c8137f56e6d9e1222` with
  `48ff510adf2700124924a1922d2a7547ab641986`. Only the EditorKit highlight
  implementation and the new test file differ. The same two files apply
  to the mainline base, producing `169495441f096935718956f240fd2d37ab1b4646`.
- M1 Pro, arm64, macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Release with
  testability enabled. The [typing gate](../release-performance.md) remains open.

**Typing latency gate failed.** The change removes redundant fragment rebuilds
but increases immediate misses when toggling headings in a tall window. Keep
this candidate out of release builds until that regression is resolved.

## Reproduction and cause

Removing `# ` from the beginning of a heading joins its syntax attributes
with the plain paragraphs below it. The original highlighter checked whether
an entire incoming style run already matched storage. If the heading differed,
it wrote the entire run. That marked unchanged paragraphs as edited and TextKit
rebuilt the corresponding fragment views on the next display cycle.

`HighlightInvalidationTests` observes `NSTextStorage` before it processes each
edit. With `Title` followed by 60 paragraphs, deleting the heading prefix caused
an attribute write spanning 1,146 UTF-16 units. The updated write stays inside
the first line. A second case changes the beginning, an emoji in the middle,
and the end of a single 770-unit run inside a larger document. Storage originally
reported all 770 units in each case. It now reports one, two and two respectively,
with the expected attributes and no edit for identical input. Both cases failed
on the baseline and passed after the fix.

The highlighter compares the first and last effective attribute ranges bounded
by the incoming run. It skips matching edges and keeps a single write for the
interior. A uniform run needs just the existing first lookup. When the incoming
run lacks a font, text storage may fill in missing fonts differently depending
on the edited span. Those runs keep the previous whole-run behavior. Separate
checks compared 98,304 deterministic changes on two native text storages,
including marker identities, overlapping ranges and omitted fonts. They matched
in text, attributes and expected edit bounds. Existing source, composition,
selection, undo, Find decoration, image and fold handling remain in place.

## Measurements

The hosted probe used a real `MarkdownEditorView` bound to an app session. It
inserted or removed `# ` at the first paragraph of a 1,048,600-byte document
of 18,725 identical 56-byte paragraphs. Windows measured 800 by 240 or 800 by
840 points. Other cases alternated a plain `a` or a line break and deletion in
the sixth paragraph, or inserted `a` below a Chinese heading on
`Fixtures/large-1mb.md`. Each case made twelve edits, allowed 80 ms for the
subsequent highlight between edits and checked the session version, native text,
session text and new highlight revision. The test records the first insertion.

The first interval contains input, `Task.yield()` and the scheduled public-view
update through layout. A separate interval measures `super.layout()` in
`MarkdownSTTextView` after the debounced highlight returns. It excludes the
20 ms debounce, the parser, the subsequent scan of fragment view identities and
any screen refresh. The scan counts new object identifiers since the preceding
layout. These temporary probes are absent from the production change. The
PerformanceTests executable was identical between arms within each comparison.

We ran the traced workloads in BAAB and ABBA order. A is the integration
control and B contains the change. The table includes all 48 edits per arm
for each workload, including the first edit of every process. Each cell shows
control → change. Load averages ranged from 20.27 to 24.54.

| Workload | Median attribute span (UTF-16) | Median new views | Median subsequent layout (ms) | Maximum (ms) |
| --- | ---: | ---: | ---: | ---: |
| Toggle heading, 840 pt | 6,664 → 58 | 79 → 2 | 12.130 → 3.362 | 15.089 → 14.179 |
| Toggle heading, 240 pt | 4,145 → 57 | 23 → 2 | 5.042 → 2.298 | 14.363 → 7.479 |
| Type after Unicode heading | 169.5 → 10.5 | 8 → 2 | 2.222 → 1.126 | 4.204 → 5.030 |

In the taller window all fragment view identities changed on 48/48 edits
before the fix and 12/48 afterwards. The first three edits of each run still
expanded the highlight window and changed both ends. In the remaining 36 the
median fell from 11.939 to 2.936 ms. The shorter window went from 48/48 to
0/48 full replacements. Plain characters and line breaks had a second layout
on only 4/48 edits each in both arms. Their median was zero in both arms.

The traced immediate interval reached 16 ms on 19/240 control edits and
36/240 changed edits. Across all 480 edits every highlight started after
that interval. The median subsequent layout improved, but the immediate
measurements still include misses and the mixed document had a higher
worst subsequent layout. No interval measures physical display latency.

## Input and display spikes

Reclassifying nine earlier active-export samples showed editor layout inside
AppKit's display cycle in the two intervals over 16 ms. Editor layout appeared in
9/35 stacks in the 17.202 ms interval and 7/40 in the 21.792 ms interval.
All 16 also contained `NSDisplayCycle`. Core Animation transaction
commits appeared in 6 and 5 samples respectively. These are overlapping counts.
Six new traced export first keys completed before highlight application.

One traced line break took 43.297 ms through the public update. The insertion
handler took 3.143 ms, `super.layout()` took 1.625 ms and three representable
updates totaled 0.152 ms. The highlight began 68.250 ms after the start. There
was no stack sample for that key. The deferred fix cannot explain this spike.

A separate diagnostic sampled the main thread of the updated test process on
72 edits under high load (one-minute averages 44.80 to 50.31). Five of the
24 line break insertions and removals exceeded 16 ms. Four spent 12.705 to
13.643 ms between yielding and resuming, including 9.479 to 12.057 ms of
main-thread CPU. The fifth spent 8.249 ms in the explicit layout after resuming.
Editor layout appeared in 26 of 128 slow stacks and 54 of 247 faster ones.
Neither group showed highlight application. For the five slow edits, median
main-thread CPU was 14.748 ms versus 5.746 ms for the other 19, with 36.02
versus 34.05 million median instructions. The sampler and load affect timing.
These observations do not identify one cause for the remaining outliers.

## Checks without layout tracing

- In six active HTML export edits per arm the median first update was
  7.529 → 5.779 ms and the maximum was 12.655 → 11.137 ms. In six equivalent
  no-export edits the median was 5.383 → 5.147 ms and the maximum was
  9.899 → 10.537 ms. Both arms passed the 16 ms checks.
- The public editor input, typing and two visible highlight tests passed twice
  per arm. The maximum across the four highlight fixtures was 36.571 → 32.334 ms
  against 50 ms. Six further public editor trials per arm also passed for
  ordinary, paired and marked text. The highest recorded marked-text update
  across both sets was 5.970 → 6.693 ms.
- In a separate custom check inserting at the caret below a Unicode heading,
  the first ABBA comparison gave medians of 7.732 → 8.616 ms and BAAB gave
  8.579 → 6.502 ms. Across the two orders the median was 8.081 → 7.837 ms
  and the maximum was 15.834 → 16.330 ms. One of 48 changed edits failed the
  16 ms assertion, versus none of 48 control edits. The failing insertion
  itself took 3.515 ms. We retained this failure in the original result.
  Repeating BAAB and ABBA with those same binaries yielded another 48 edits
  per arm. The median was 8.285 → 8.188 ms, the maximum 16.734 → 20.383 ms,
  and the retry recorded one control and two changed misses.

The five traced workloads were repeated in ABBA and BAAB order with the event
log, view scan, stack sampling and CPU counters disabled. The same timing and
content assertions were used. These diagnostic tests counted 16 ms misses
offline. One-minute load ranged from 9.85 to 21.35. Each workload
contributes all 48 first updates per arm.

| First update | Median (ms) | Maximum (ms) | At least 16 ms |
| --- | ---: | ---: | ---: |
| Newline | 14.395 → 13.127 | 22.162 → 24.253 | 15/48 → 15/48 |
| Plain character | 10.894 → 11.230 | 26.042 → 16.823 | 7/48 → 2/48 |
| Below Unicode heading | 9.112 → 8.264 | 18.906 → 21.765 | 1/48 → 2/48 |
| Heading at 240 pt | 9.113 → 11.421 | 19.659 → 21.423 | 2/48 → 9/48 |
| Heading at 840 pt | 6.791 → 9.421 | 12.570 → 23.271 | 0/48 → 12/48 |
| All edits | 8.899 → 10.266 | 26.042 → 24.253 | 25/240 → 40/240 |

The first six edits of each tall-window run had a median of 7.530 → 7.738 ms.
The last six had a median of 6.640 → 15.342 ms and included every tall-window
miss. The traced comparison also saw both versions replace just two views
per immediate update during those last six edits. The following highlight
had less work to do, yet the next input was often slower.

## CPU and instruction counts

Another ABBA experiment recorded main-thread counters before input, at the end
of insertion, after the public update and after the subsequent display. Each
arm had 24 edits per case. Load ranged from 17.86 to 29.74. The entire interval
includes main-thread work during the wait, including display and highlighting.
The table shows medians and counts at or above 16 ms.

| Height, wait | First update (million instructions) | First update (ms) | Misses | Entire interval (million instructions) | Entire interval CPU (ms) |
| --- | ---: | ---: | ---: | ---: | ---: |
| 840 pt, 80 ms | 51.318 → 51.861 | 6.891 → 9.436 | 0 → 8 | 220.133 → 116.996 | 29.247 → 24.798 |
| 240 pt, 80 ms | 30.381 → 30.033 | 9.469 → 5.615 | 0 → 0 | 86.938 → 58.531 | 18.044 → 12.139 |
| 840 pt, 200 ms | 53.494 → 53.210 | 18.357 → 17.868 | 14 → 14 | 221.838 → 118.360 | 42.246 → 31.830 |

In the 840 pt, 80 ms case, efficiency cores accounted for a majority of cycles
in 0/24 control and 8/24 changed first updates. Six of those eight missed
16 ms, versus two of the other sixteen. With a 200 ms wait, both versions had
18/24 efficiency-majority updates and 14/24 misses. The lower total CPU cost
coexists with slower immediate updates. The counters cannot establish why the
scheduler placed those intervals on particular cores.

## Editor key events

The hosted editor received synthetic `NSEvent` values through `keyDown(with:)`
for Space and Backspace immediately after `#` in `#An ordinary…`, or Return
and Backspace in the sixth paragraph. The tests checked caret position, document
and highlight revisions and final text. They ran in BAAB and ABBA order with
80 ms waits and main-thread counters, without stack or view sampling. Load was
14.73 to 18.50. Every key is included. Misses were counted from the timings.

| First update | Median (ms) | Maximum (ms) | At least 16 ms | Majority of cycles on efficiency cores |
| --- | ---: | ---: | ---: | ---: |
| Space and Backspace, 840 pt | 7.959 → 11.171 | 23.138 → 26.577 | 2/48 → 12/48 | 5/48 → 20/48 |
| Space and Backspace, 240 pt | 13.199 → 13.762 | 29.313 → 68.747 | 14/48 → 16/48 | 35/48 → 34/48 |
| Return and Backspace, 240 pt | 13.612 → 12.346 | 19.595 → 22.181 | 13/48 → 13/48 | 31/48 → 32/48 |

All 14 tall-window misses and all 26 Return or Backspace misses in the newline
case had a majority of main-thread cycles on efficiency cores. The tall-window
median across the entire interval fell from 214.019 to 105.296 million
instructions. The 240 pt heading test ran first and the first key in all eight
processes exceeded 16 ms. The worst, 68.747 ms, included about 21.125 ms in
the handler and 47.668 ms afterwards. Startup costs are unresolved. These
results cover the editor handler and public update through layout. They do not
measure hardware events or pixel presentation. The machine also exceeded the
quiet-load threshold for release measurements.

## Regression checks

The integration build passed `make -k test` with the same 347 app-hosted and
performance tests as the preceding P2 run. Across those and six Swift packages,
2,420 passed and 29 were skipped. All 414 frontend tests, tooling and sandbox
checks passed. The isolated mainline build with this change alone also passed
625 EditorKit tests, including both new regression tests, with seven skipped.
Both modified Swift files passed formatting and strict SwiftLint.
These runs did not exercise `PlainsongUITests` or a physical keyboard.
