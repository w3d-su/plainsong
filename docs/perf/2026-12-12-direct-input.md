# Direct insertion and Return in the macOS editor

Measured on 2026-12-12 with an arm64 Apple M1 Pro, macOS 27.0 (26A428) and Xcode
27.0 (27A5194q). The tests use Release with testability enabled. The starting
commit is `109a5f0d16fb79661f11a60bd222cdedbbbf4d80`. The fixture also includes
[the preceding local integration](2026-12-12-continuous-typing.md). The original
P2 tree A is `d1a8765ca597edc30b5ede3c8137f56e6d9e1222`. B includes the smaller
highlight writes and D also includes the native source cache. D is
`9ef6208ab31ce9d70d0989e93791bf35353838c1`. F adds this change at
`a7810b00620e0362569a8b4bab0cd1470f087e55` on P2 or
`4cb651026aef1c368847d10005361882532316e1` on the starting commit. Tree IDs
exclude the measurement notes.

## Where the extra work came from

The proxy binding schedules a debounced highlight on a native edit. If SwiftUI
observes the same write it schedules another one, advancing the revision again.
The view reads this state, so the second request costs another body evaluation
and another `updateNSView` even though the debounce can cancel the first parse.
This work was present in A too. It explains avoidable cost common to these versions.
It does not establish that the previous two optimizations added a layout pass.

A public editor regression test primes a stable viewport and replaces a single
character. D advanced the applied revision from 4 to 6 while the document changed
once. The expected next revision was 5. The scheduler now consumes at most one
observation for the same app binding and the same live UTF-8 buffer while that
edit is waiting. No pointer escapes the two buffer access scopes. A different
source or binding, a new request, starting the parse, or cancellation invalidates
that proof. Without a visible range and in inline fold mode the selection-sensitive
path still schedules a fresh request. The 20 ms debounce is unchanged.

## Work counts and timing controls

In an instrumented comparison we counted SwiftUI body evaluations, requests,
representable updates, outer editor layouts and size changes up to the first
hosted update. I tracked D. E merged matching binding observations. The
production change additionally guards the viewport and inline fold mode. The
order was `IEEIEIIE`. Each run used four scenarios with twelve edits each. After
the first key per scenario all 176 edits per arm had these counts.

| Per edit | I | E |
| --- | ---: | ---: |
| SwiftUI body evaluations | 2 | 1 |
| Highlight requests | 2 | 1 |
| Representable updates | 2 | 1 |
| Outer editor layout calls | 1 | 1 |

Each line break and its removal changed the document height by 16 points in
both versions. Ordinary letters left the height unchanged. The counters do not
measure internal TextKit iterations. With all 48 edits per scenario included,
median main-thread instructions after the input operation fell from 18.795 to
18.060 million for letters, 23.935 to 23.120 million for direct line breaks,
23.735 to 23.060 million for Return and 38.545 to 38.060 million in the taller
heading case. Wall time varied in both directions, including 15.294 to 16.012 ms
for Return in this diagnostic run.

An earlier three-way run (`ABDDBABDAADB`, 1,008 edits, sampled one-minute load
105.84–193.44 at launch) reproduced the apparent slowdown for ordinary direct
edits. A took 8.464 ms and D took 9.368 ms. During the yield after input,
efficiency-core cycles exceeded performance-core cycles on 20 of 48 edits in A
and 31 of 48 in D. Within those groups A and D took 11.774 and 11.020 ms. In the
remaining group they took 5.730 and 3.960 ms. These are medians and a diagnostic
association. They do not identify what made the OS choose a core. The same run
had faster combined insertion/removal medians for direct line breaks and Return
in D than in A. In a separate 192-edit stack sample, 30 samples in D's Return and
Backspace handlers included cursor hiding. There were none in its direct line
break handlers. Counts are inclusive and cannot be converted to durations.

## Reproduction

Run `PerformanceTests/AppBackedEditorPerformanceTests/testHostedTypingSchedulesOneHighlightForAnUnchangedViewport`
and the `EditorHighlightSchedulerTests` package tests. The hosted fixture uses
`NSHostingController`, a real app binding and a Markdown editor. For the timing
runs repeat `An ordinary paragraph with enough words to fill a line.` plus LF
18,725 times (1,048,600 bytes). Place the caret four UTF-16 units into paragraph
six. Wait for initial highlighting and 85 ms. Use `insertText` with explicit
ranges for the direct cases and `keyDown` with Return or Backspace for the key
case. Use the existing `measureHostedUpdate` helper, then display, cancel the
fixture's scheduled app work, and allow 80 ms before the next edit. The ordinary
window is 800 × 240 points, the tall heading window 800 × 840. Heading toggles
replace the leading `# ` or type a space after `#`. The mixed case types after
`# 前言 🇹🇼` and LF prepended to `Fixtures/large-1mb.md`. The local measurement
archive contains exact sources, order, raw logs, per-edit CSVs and replay scripts.

## Release comparison

D and F ran in order `DFFDFDDF` with identical PerformanceTests executable hashes.
The test target includes the probe. The application does not contain the temporary
body counters or stack sampler. All 672 edits had a newer applied highlight after
the wait. The launch loads ranged from 154.10 to 208.93. Each cell shows median
milliseconds to the public update and the number at or above 16 ms.

| Operation | n per arm | D | F |
| --- | ---: | ---: | ---: |
| Direct letter insertion | 24 | 10.056 / 1 | 8.748 / 1 |
| Remove that letter | 24 | 7.807 / 0 | 8.634 / 1 |
| Direct LF insertion | 24 | 10.195 / 3 | 8.227 / 1 |
| Remove that LF | 24 | 9.070 / 2 | 8.066 / 1 |
| Return via keyDown | 24 | 11.008 / 6 | 14.398 / 10 |
| Backspace via keyDown | 24 | 10.319 / 3 | 12.105 / 3 |
| Continuous insertion after Unicode heading | 48 | 6.440 / 1 | 6.029 / 1 |
| Tall heading toggle, both directions | 48 | 8.957 / 11 | 8.122 / 8 |
| Small heading toggle, both directions | 48 | 8.275 / 2 | 7.771 / 2 |
| Tall Space and Backspace | 48 | 9.163 / 13 | 8.445 / 9 |

Return was slower in this block. After excluding the first Return of each process,
D and F took 9.737 and 11.655 ms. The median handler was 2.291 and 2.252 ms, and
the following update took 6.616 and 8.220 ms. In F the six slower events all had
more efficiency-core cycles over the measured key interval. The corresponding
median instruction counts for the whole cycle, including subsequent display and
highlight work, were 44.814 million on those six and 44.077 million on the
other fourteen. Instruction counts for a given edit also moved between the
measured update and work after it. A shorter first interval alone can overstate
the saving. Medians of individual phases are not additive.

The controlled Release budget block used `FDDF`. All four named tests passed in
each invocation. F maxima were 5.954 ms for ordinary hosted typing, 5.523 ms for a
pair, 6.465 ms for marked input and 29.504 ms for isolated visible highlighting.
D maxima were 6.729, 3.767, 5.804 and 42.266 ms respectively. The isolated
highlight test does not use this scheduler. Passing that block alone cannot
establish the [release performance gates](../release-performance.md).

## Consecutive inputs without removals

A second comparison used `FDDFDFFD`. Each of the 32 streams inserted twelve
characters without removing any. We kept the 800 × 240 point window and collected
additional main-thread counters around the input, the public update and the
explicit `window.displayIfNeeded()` call. Launch load ranged from 167.72 to 211.96.
The first pair in each row is time through the hosted update and the second pair
is time through that window call. Each arm has 48 events. Times are medians in ms.

| Stream | D update | F update | D window | F window | Window ≥16 ms D / F |
| --- | ---: | ---: | ---: | ---: | ---: |
| Letters, 80 ms waits | 5.954 | 6.965 | 5.976 | 6.978 | 1 / 0 |
| Direct LF, 80 ms waits | 6.944 | 9.194 | 7.096 | 9.591 | 1 / 3 |
| Return, 80 ms waits | 12.166 | 9.892 | 12.182 | 9.907 | 8 / 6 |
| Letters, no added wait between events | 2.599 | 2.493 | 2.942 | 2.815 | 0 / 0 |

D and F both scrolled by 52 points by the twelfth line break. Text, document
version, caret and final highlight checks passed. Only the eleven intermediate
samples in each of the eight rapid runs had no highlight advance yet. Those
bursts advanced 25 revisions in D and 13 in F including initial viewport work.
For consecutive direct LF, median main-thread instructions through window
display fell from 24.812 to 24.218 million, but the number of efficiency-majority
events rose from 21 to 26. In that group, the median wall time minus main-thread
CPU rose from 1.270 to 1.933 ms. For the other events, median window time fell
from 5.454 to 4.897 ms. This is one reason to keep the absolute timing result
separate from the observed reduction in work.

The first Return in each stream cost 18.532 ms in D and 24.213 ms in F through
the explicit window call. The following 44 events per arm took 11.426 and 9.649
ms respectively. F still had a 45.219 ms public update on the ninth Return of one
stream. Its handler took about 32.8 ms with about 2.1 ms of main-thread CPU. This
event had counters only. It has no stack identifying the wait.

In the separate A and D stack run, 140 of the 162 samples in the first Return
handlers were in `NSTextInputContext.handleEvent`. Of those, 89 included both a
one-time dispatch and initialization of an AppKit controller, and 74 included
`dlopen` during that initialization. The initialization appeared in none of the
123 samples on later Return events. We did not change input method handling,
invoke private system APIs or send synthetic events in the application.

## Reversing the order and separating Return from Backspace

We ran only the Return and Backspace test in `FDDFDFFD` order, reusing the
binaries from the 672-edit run. Launch load was 240.97–248.82. The 24 Return
insertions per arm took 12.844 ms in D and 14.147 ms in F, with seven events at
or above 16 ms in each arm. Backspace took 11.250 and 9.922 ms respectively.

Pooling just the Return insertions from those two alternating-edit runs gives
48 per arm. D and F took 12.230 and 14.210 ms, with 13 and 17 events at or above
16 ms. Removing the first Return per process leaves 40 per arm at 9.816 and
13.262 ms. The medians for those 40 events were 25.746 and 25.259 million
main-thread instructions, 7.653 and 8.898 ms of main-thread CPU, and 1.425 and
2.559 ms of elapsed time outside that CPU measurement. F had a lower median in
three of eight adjacent launch pairs including first events. The slower results
cannot be explained by first-use initialization alone.

We also repeated the four consecutive-insertion cases in `DFFDFDDF` order with
the same executables as the first stream comparison. Launch load was 233.74–246.70.
The second block alone took 8.267 and 8.049 ms through the window call for
letters, 10.340 and 9.005 ms for direct LF, 13.745 and 12.201 ms for Return, and
3.117 and 3.146 ms for rapid input. Pooling both orders gives 96 events per arm
per row. Medians and p95 are in ms. The last column counts the adjacent pairs
in which F had a lower median through the window call.

| Stream | Public update D / F | Window D / F | Window p95 D / F | Window ≥16 ms D / F | F lower |
| --- | ---: | ---: | ---: | ---: | ---: |
| Letters | 6.632 / 7.449 | 6.983 / 7.464 | 15.371 / 15.204 | 4 / 3 | 5 of 8 |
| Direct LF | 8.097 / 9.137 | 8.521 / 9.324 | 19.294 / 17.950 | 11 / 9 | 3 of 8 |
| Return | 12.806 / 10.844 | 12.826 / 11.012 | 20.267 / 23.919 | 25 / 23 | 5 of 8 |
| Rapid letters | 2.677 / 2.808 | 2.988 / 3.060 | 5.592 / 6.140 | 0 / 2 | 3 of 8 |

All 64 streams applied the final highlight. The last observed revision advanced
by 2 in D and by 1 in F for every paced stream. The 16 rapid streams advanced
by 25 and 13 respectively on the final observation. All 176 interim rapid
observations preceded the first new applied highlight. Both arms scrolled by 52
points for every sequence of twelve line breaks and stayed put for letters.
Median main-thread instructions through display fell in every row, including
24.908 to 24.280 million for direct LF. For LF the handler took 1.763 and 1.696 ms
and the following public update took 5.926 and 7.442 ms. The count of events with
more efficiency-core cycles was 46 in each arm. The core mix alone does not
explain the difference. No extra outer layout or change in scroll was observed.

Two rapid events in the same F launch (`reverse-5-F`, third and fourth keys)
took 132.324 and 58.689 ms to the public update. Input took 0.726 and 0.975 ms.
The update intervals took 131.610 and 57.725 ms, of which 20.809 and 23.292 ms
were main-thread CPU. The explicit window calls took less than 0.003 ms each.
The applied highlight revision stayed at 1 across both events. These counters
locate the interval without identifying a specific blocking call or CPU stack.

### Isolated rapid input check

A separate `FDDFDFFDDFFDFDDF` run used the same binaries and only
`testChainRapid`. Launch load was 276.12–402.05. Across 96 keys per arm the
public update medians were 2.623 and 3.642 ms, p95 was 5.931 and 6.798 ms, and
0 and 1 events reached 16 ms. The adjacent spikes did not repeat. A first F
key took 30.000 ms. Its update took 28.191 ms with 22.150 ms of main-thread CPU.
This event had a different CPU fraction. The measurements do not establish a
common cause. Every stream applied a final highlight. Final observed revision
deltas were 25 in D and 12–14 in F.

We split these observations after the run by the work done during the explicit
window call. The call took either about 3,000 main-thread instructions or
1.29–1.40 million. Using 100,000 instructions to separate those clusters, the
first group grew from 43 to 49 events. Its preceding public update took 4.121 and
4.338 ms. The other group shrank from 53 to 47 events and took 2.194 and 2.348 ms.
The median differences within each group were under 0.22 ms. The slower group
crossing half of the events contributes to the larger pooled median difference.
This exploratory split cannot establish why the timing of the work changed.

## Validation and limits

The P2 integration ran `make -k test SHARED_PACKAGE_BUILD=1` with the prior
hosted selection plus the new hosted test. The run used six package suites and
348 hosted cases including the opt-in typing and schedule checks. The 2,458
native cases comprised 2,428 passes, 29 skips and one failure. The four new tests
passed. The edit, undo and redo stress check reported zero drops in 60 actions.
All 414 frontend and 135 tooling tests passed, as did both sandbox checks.
The standalone EditorKit run on the pinned commit plus the editor changes had
631 passes, 7 skips and two failures. Both commands returned nonzero.

The following Debug maxima in ms exceeded the existing thresholds. The three
retries in each row used the same built test products and only the affected
cases. We retain the original failures.

| Workload | Limit | Original | Retry 1 | Retry 2 | Retry 3 |
| --- | ---: | ---: | ---: | ---: | ---: |
| P2, end of 1 MB Markdown, prose | 50 | 86.379 | 33.684 | 39.033 | 30.697 |
| Standalone, MDX `<` trigger | 16 | 19.150 | 0.339 | 0.332 | 0.287 |
| Standalone, visible link folding | 50 | 178.362 | 17.244 | 16.463 | 16.154 |

The trigger and link cases took 0.628 and 17.056 ms in the P2 suite. None of the
three failed cases exercises the new SwiftUI observation path. We ran formatting
in a separate copy and checked the four Swift changes with SwiftFormat and strict
SwiftLint. We left unrelated formatting changes in the copy.

These results support dropping a duplicate request. The large variation across
orders, conditions and adjacent launches prevents a general latency claim. The
hosted update includes a yield and layout. Even the window measurement ends at a
synchronous call, before a physical display observation. There were no system
keystrokes, XCUITests or measured hardware display latencies. The release gates
remain open.
