# Mermaid rendering, initial file publication and input during export

December 21, 2026 (local time). Draft #396. This entry follows the [revision and capture report](2026-12-20-export-render-and-typing.md) and records the [implementation decision](../decisions/2026-12-21-export-diagrams-and-input.md). Reproduction instructions, sample counts and checksums are in the [evidence directory](../evidence/2026-12-21-export-diagrams-and-input/).

## Result and scope

Two separate effects contributed to the original 160-diagram timeout. The combined fix finished the 160, 320 and 400 diagram fixtures. First writes to local files no longer show the cold Foundation stall. For the short PDF, the sustained median and Return p95 improved at matched deadlines during export. A follow-up covering 30 fixed deadlines found a higher p95 and more late events after export. Both results matter for the typing gate.

**Keep the draft open.** Six active input deadlines still reached 16 ms in the 88-process comparison. Median changes vary by key and process. The measurements end at a hosted display request. No physical key-to-screen result is available. Keep the [no-regression requirement and strict physical typing budget](../release-performance.md), the 15-second render deadline, the 2-second dispatch watchdog and the existing E9 thresholds.

## Revision, environment and method

The worktree starts at `489175a492a57ec47fc6bf2f332014f70378c96f` on `phase3-pdf-export-input`. Its first local review produced tree `54364519bbcaaaa3003d483b8ad8a11a9fbcf4ad`. The first cold comparison uses the follow-up at tree `0dd993052ad3a571f97f8617d13d7f3e7887b79d` merged locally with main `5afbfd3fa1935ebd63a22a617bf5db7a65d969a7`, yielding `24dc039b1dd6f47df90eb972755f115684b3c88f`. These are local trees, not remote CI runs. The [first manifest](../evidence/2026-12-21-export-diagrams-and-input/comparison/short-1/manifest.json) records the executable, resource, test and source identities. Each formal series used the same machine, an eight-core M1 Pro with 16 GiB RAM, macOS 27.0 (26A428), Xcode 27.0 (27A5194q) and native arm64 Release with testability enabled. Sandboxed renderer checks run separately.

## Why the initial Mermaid render timed out

The [earlier reproduction](2026-12-20-export-render-and-typing.md) separated two failures. A valid late completion could lose its **timing sample** after two seconds. #396 now validates the render ID and document revision independently. The 160-diagram case could also **fail to complete** before the 15-second limit. In those runs the renderer never started HTML preparation or PDF capture.

I used the [same numbered flowcharts](../evidence/2026-12-20-export-render-and-typing/diagrams.py) on a fresh hidden page per run. A [diagnostic renderer](../evidence/2026-12-21-export-diagrams-and-input/probe/) recorded native stages and a batch of page measurements per eight diagrams. The native start and finish include page setup. The geometry measurements use WebKit's quantized page clock. The table includes every run in the crossed series. Values are seconds through the initial render. A timeout includes the native time before the 15-second wait and delivery of the failure.

| When the page inserts SVGs | Receiver returns its promise | 160 diagrams | 320 diagrams |
| --- | --- | --- | --- |
| After each diagram | No | timeout 15.531, 15.437 | timeout 15.706, 15.837 |
| After each diagram | Yes | 5.757, 5.823 | timeout 15.596, 15.666 |
| After the final measurement | No | 4.518, 1.817 | 13.644, 14.336 |
| After the final measurement | Yes | 1.816, 1.817 | 3.243, 3.327 |

Each test diagram took 19 measured geometry or style reads. With the bridge awaiting the render, attaching each SVG immediately made the next diagram's first `getBoundingClientRect()` increasingly expensive. The first 32 diagrams spent 5.88 and 6.06 ms each on those reads. The last 32 spent 46.97 and 46.38 ms. This first bounds read was the largest measured read in every one of the 320 diagrams in those two runs. With identical inputs and deferred insertion, the corresponding means were 1.66 and 1.78 ms initially, then 1.56 and 1.81 ms. The number of measurements stayed constant. Live insertion made each successive measurement revisit an increasingly large page.

Keeping the native call outstanding also matters. With insertion already deferred, the last 32 diagrams at size 320 took 57.00 and 60.53 ms apiece with an immediate return, including Mermaid's other work. They took 7.72 and 8.16 ms with the promise. We can attribute this difference to the lifetime of the WebKit call in this experiment. The traces cannot identify a private WebKit scheduling mechanism.

The [31-run record](../evidence/2026-12-21-export-diagrams-and-input/probe/summary.tsv) includes exploratory and reverse-order controls. Some old 160 runs succeeded. Holding only the SVG styles timed out in its single exploratory run. The combined change finished the repeat 160 measurements in 1.871 and 1.886 seconds, the repeat 320 in 3.241 seconds and the dark 400 in 4.050 seconds. These cases cover the reported workload. Different diagrams can still exhaust the unchanged deadline.

## Renderer output and timeout controls

The [integrated Release helper](../evidence/2026-12-21-export-diagrams-and-input/runtime/integrated/diagrams.json) returned all ten files, including all three diagram counts in HTML and PDF. The six 160-diagram light and dark exports took 2.486–2.710 seconds end to end. The dark 320 took 4.545–4.895 seconds. The light 400 took 5.497–6.030 seconds. The five PDFs contained 13 pages, 3,600 node boxes and 2,400 connectors. The label checks use PDFium and the raster checks use Poppler. Every HTML check validated the diagram count, order and numbered labels. No probe reduced the number of diagrams, substituted a placeholder for a graph or relaxed the timeout.

[Negative controls](../evidence/2026-12-21-export-diagrams-and-input/runtime/integrated/checks.json) still reject a wrong revision and a 16-second delay without writing bytes. A deliberate 2.5-second delay returned the correct revision and no timing sample for HTML and PDF. The offline and parent-death checks also passed. The activation observer found 194 prohibited policies and four early lookups without a registered application. It did not classify those four lookups as successes.

The [duplicate and failure case](../evidence/2026-12-21-export-diagrams-and-input/runtime/integrated/mixed.json) puts an invalid block between two groups of 64 identical charts. Both Markdown and MDX retained 128 distinct SVG root IDs with the error at index 64. Each two-page PDF contained 256 ordered labels, the error and both text sentinels. The four exports took 1.926–2.452 seconds.

The [ad hoc universal build](../evidence/2026-12-21-export-diagrams-and-input/runtime/universal/diagrams.json) produced eight 160-diagram exports in 2.412–2.844 seconds, two 320-diagram exports in 4.379–4.821 seconds and two 400-diagram exports in 5.385–5.849 seconds. All six PDFs passed the checks on all 15 pages. The [x86_64 slice under Rosetta](../evidence/2026-12-21-export-diagrams-and-input/runtime/universal/translated.json) took 3.000 and 2.841 seconds for the light 160-diagram HTML and PDF. I compared the complete HTML bytes and the RGB of each PDF page for every matching size and theme in the three sets. The eight cases matched across all 24 exports. PDF metadata can differ. Native Intel still needs testing.

### Capture scheduling

I crossed the offscreen capture reply with WebKit's inactive scheduling policy using a single instrumented renderer and the same 1,048,962-byte input. Each combination ran four times in a balanced order. The child stayed background-only. Each render returned version 11 with the expected 1,274 missing assets and zero shrunken pages. PDFium verified the same extracted text and the same 72 dpi RGB output on all 51 pages of all 16 files.

| Inactive scheduling | Reply after requesting each PDF piece | Initial JavaScript median (ms) | Total median (s) | Range (s) |
| --- | --- | ---: | ---: | ---: |
| Default | Yes | 1,090 | 7.434 | 7.337–7.921 |
| None | Yes | 1,038 | 7.499 | 7.332–7.598 |
| Default | No | 997 | 17.211 | 16.246–17.515 |
| None | No | 1,101 | 16.660 | 16.499–18.160 |

The 15-second deadline applies to the initial render. The extra time in the last two rows was later in the export. Disabling inactive scheduling did not reproduce the capture improvement. Keep the existing macOS 27 restriction for windowless captures. These diagnostic runs do not establish a WebKit implementation detail or resolve the older macOS and physical Print checks.

## What happens on the first write

The [earlier crossed test](2026-12-20-export-render-and-typing.md#first-file-written-in-a-new-process) localized the first long publication to the first call to `FileManager.isUbiquitousItem(at:)`. A query against the app's temporary directory moved that cost to the worker while retaining all destination checks. On the previous revision every one of the 20 first PDF completion intervals took over 20 ms.

The pilot starts a single process-wide utility task after destination inspection, overlapping the query with the worker. The [113 instrumented launches](../evidence/2026-12-21-export-diagrams-and-input/diagnostics/) observed exactly one preparation per host on a background thread. It took 16.047–42.546 ms with a median of 22.194 ms. The remaining wait at the first post-capture join ranged up to 0.002791 ms. Some diagnostic variants also joined before launch.

For the formal comparison I moved the final join after the artifact-ready observer. Any outstanding wait is included in the publication interval. The app rechecks the operation and ownership after suspension. The interval includes validation, the synchronous writer, cleanup and completion feedback. These tests use new local files. They cannot establish the time required for cloud coordination, a slow filesystem or a busy destination.

A second [crossed publication probe](../evidence/2026-12-21-export-diagrams-and-input/runtime/publication.json) varied the first product in eight fresh hosts using the same instrumentation as the [earlier four](../evidence/2026-12-20-export-render-and-typing/publication.json). Each host wrote four separate files. Load before launch ranged from 6.81 to 13.43. The two sessions were measured on different dates. Each cell is in ms.

| First file | Earlier writer median (2 each) | New writer median (4 each) | New writer max | New ready to finish median | New ready to finish max |
| --- | ---: | ---: | ---: | ---: | ---: |
| PDF | 30.609 | 2.475 | 3.372 | 2.707 | 3.572 |
| HTML | 31.507 | 2.641 | 10.050 | 2.868 | 10.339 |

The slowest first HTML write spent 7.756 ms writing the staged file. The final publication step for that file took 0.585 ms. For later exports the writer medians were 2.119 ms for PDF and 2.146 ms for HTML.

## Short PDF investigation

The prior 12 matched launch pairs showed a sustained median increase from 5.559 to 5.833 ms and a Return p95 increase from 8.687 to 9.318 ms. An initial [four-pair pilot](../evidence/2026-12-21-export-diagrams-and-input/comparison/pilot/paired.tsv) using background preparation with eager AppKit had a lower matched median (5.958 → 5.461 ms) and lower p95 (14.897 → 6.966 ms). The pilot had three active PDF delays of at least 16 ms on the candidate. I excluded the pilot and all instrumented runs from the formal comparison.

### Cursor and window events

Main-thread stack samples caught `STTextView.keyDown` calling `NSCursor.setHiddenUntilMouseMoves(true)` and waiting in the window system. The diagnostic test timed the original cursor call and checked the call count. Every Return made one call. Backspace made none. The test also recorded thread counters. Performance cores accounted for more time than efficiency cores on all 2,019 sustained PDF and 3,237 sustained HTML inputs. In the idle control only 188 of 3,390 inputs had that distribution. Comparing an active export with the same app at idle would confound the result.

I kept all [diagnostic series](../evidence/2026-12-21-export-diagrams-and-input/diagnostics/summary.tsv) separate. Changing process QoS and requesting host activity did not give a consistent improvement. The first narrow comparison suggested that dropping the redundant call to construct AppKit early might help the first key. In the cold series, the first-key median went from 11.904 ms in eight standard launches to 5.401 ms in four launches without explicit initialization. The sustained median went from 6.085 to 5.473 ms.

The wider sweep varied the initial key from 8 to 80 ms in steps of 8 ms with the same 80 ms stride. Each mode had ten launches. The table covers the short PDF only. Its sustained samples include every deadline from index two to each operation's own finish. These exploratory groups differ from the matched baseline comparison.

| Initialization | First p95 (ms) | Sustained p50 (ms) | Sustained p95 (ms) | Sustained inputs ≥16 ms |
| --- | ---: | ---: | ---: | ---: |
| Eager AppKit, overlap preparation | 17.041 | 5.668 | 7.380 | 0 / 177 |
| Eager AppKit, wait before launch | 14.153 | 5.517 | 8.388 | 0 / 179 |
| Let WebKit initialize AppKit, overlap preparation | 11.776 | 5.564 | 8.139 | 0 / 178 |
| Let WebKit initialize AppKit, wait before launch | 13.876 | 5.607 | 8.903 | 1 / 181 |

The wider sweep shows a tradeoff. The first PDF p95 and sustained median fell in the third row, but its sustained p95 rose. HTML first-key p95 also rose from 10.981 to 16.704 ms. A front-end test overlapped the very first launch. Repeating that whole group of eight produced PDF sustained p95 values of 9.677, 8.501, 8.598 and 9.725 ms in the same row order. Both sets remain in the archive. Launch phase and machine load matter. Delaying launch to avoid a specific key is unreliable.

In [16 more launches](../evidence/2026-12-21-export-diagrams-and-input/diagnostics/windows.tsv) I queried only the test window ID on a background task. All 64 active Return cursor calls lasting at least 1 ms overlapped an independent slow window query. The median longest query extending past renderer exit was 23.45 ms with explicit AppKit initialization, 18.43 ms with on-demand initialization and 18.44 ms when exit handlers were also bypassed. The polling itself increases the load on the window system. These data establish overlap, without isolating a particular system service or proving that any single change removes every wait.

The renderer uses its embedded background-only policy. Across 352 diagnostic constructions AppKit reported the prohibited activation policy. Each renderer waits for an actual request before WebKit initializes AppKit. Keep normal exit handling and the protocol's successful-exit check. Nothing in the shipping build changes editor input routing, method dispatch, cursor behavior or the input schedule.

### Independent exit controls

The [shutdown experiment](../evidence/2026-12-21-export-diagrams-and-input/diagnostics/teardown.tsv) crossed explicit AppKit termination with waiting for the main run loop to reach its next idle point. Each of 32 additional host processes produced four exports. Each mode therefore has 16 observations with typing and another 16 without it. We recorded slow window queries during the interval from the return of the rendering function through 45 ms after entering termination. This includes any delay shifted ahead of the exit call.

| Renderer path | Exit to notification median, typing | Longest query median, typing | Longest query p95, typing | Longest query median, no input |
| --- | ---: | ---: | ---: | ---: |
| Normal | 4.550 | 19.824 | 32.282 | 17.849 |
| AppKit termination | 18.758 | 19.916 | 24.282 | 17.676 |
| Wait for the run loop | 4.708 | 17.408 | 27.333 | 20.646 |
| Wait and terminate through AppKit | 18.841 | 16.943 | 30.675 | 14.079 |

There were long queries without any typing. With typing, 100 of the 121 cursor calls of at least 1 ms overlapped a slow window query. Neither adjustment consistently avoided the stalls, and explicit termination added about 14 ms to the median wait for notification. The diagnostic never bypassed the parent’s successful-exit check. These 128 renderer observations all reported the prohibited activation policy.

I then separated the end of the work from the exit of the diagnostic executable. For the 64 delayed children in a new 128-child rotation, none of the window queries that overlapped the first 100 ms after the page load or last PDF piece reached 16 ms. Nine of the 64 had queries reaching that level around exit, 260 ms later. The 64 immediate controls had ten such queries. The delay is a diagnostic intervention and does not belong in the app.

Dropping a strong reference in that test did not deallocate the web view by exit. In a separate 128-child rotation, surrounding creation and each run loop iteration with an autorelease pool released the web view in all 32 delayed drop cases with a pool. It was still alive in the corresponding 32 without a pool. Immediate PDF exits with a pool still had six long queries in 16 runs, compared with five without it. Releasing a view and avoiding a delay in a separate process's window query are distinct observations.

## First comparison with main

The [plan](../evidence/2026-12-21-export-diagrams-and-input/comparison/plan.txt) predates the builds. I ran 32 adjacent main/candidate pairs on the short PDF and 12 pairs on the full PDF. Each of the 88 fresh app processes typed in an independent 1,048,600-byte English document, exported the PDF twice, then exported 1,048,962 bytes as HTML twice. The first operation in each format received Return and Backspace at 40 and 120 ms, then every 80 ms. The other operation measured the export alone. Both arms used the same 38 performance test files from the [pinned comparison](../evidence/2026-12-15-pdf-export-input/compare.py) and the same integration base. The two E9 workloads run separately.

One-minute load at launch ranged from 2.99 to 13.60 with a median of 4.67. All 11 series passed the predeclared entry and per-process checks. I kept all 88 launches and replayed every numeric record against its original test log. The [manifests, tables and commands](../evidence/2026-12-21-export-diagrams-and-input/comparison/) include stdout, stderr, input and executable hashes. The measured source has no cursor instrumentation, lifecycle logging or window polling.

### Typing across the entire active export

Due time starts at the scheduled key and includes queuing, the handler, hosted update and `displayIfNeeded`. The [full active set](../evidence/2026-12-21-export-diagrams-and-input/comparison/active.tsv) includes every key due before that arm completed. Faster exports therefore have fewer deadlines. All times in the following tables are milliseconds. Each arrow goes from main to the integrated candidate.

| Operation | Active inputs | First two keys p95 | All active p50 | All active p95 | Active ≥16 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Short PDF | 613 → 656 | 127.551 → 6.978 | 6.051 → 5.697 | 98.281 → 8.268 | 81 → 5 |
| HTML after short PDF | 776 → 984 | 19.801 → 7.820 | 5.804 → 5.866 | 33.737 → 8.188 | 66 → 0 |
| Full PDF | 2,369 → 1,170 | 123.879 → 6.830 | 11.046 → 5.927 | 20.213 → 7.808 | 475 → 1 |
| HTML after full PDF | 292 → 360 | 16.354 → 7.143 | 5.781 → 5.713 | 32.991 → 7.444 | 23 → 0 |

All 88 first-pair PDF inputs on main reached 16 ms. The candidate had zero. The worst first-pair candidate PDF input took 8.204 ms. The inactive controls remain slow. The idle p95 ranged from 19.734 to 19.978 ms between the two builds and sizes.

### Sustained typing at identical deadlines

[Paired results](../evidence/2026-12-21-export-diagrams-and-input/comparison/paired.tsv) use exactly the previous rule, which excludes the first pair and matches subsequent actions strictly before the earlier finish. Durations include any wait past completion. `Paired change` is the median of event differences. The last column counts adjacent pairs whose median increased.

| Operation | Inputs per arm | Due p50 | Due p95 | Due ≥16 | Paired change | Slower pairs |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Short PDF | 548 | 5.819 → 5.715 | 12.746 → 8.246 | 17 → 0 | −0.141 | 15 / 32 |
| Return only | 285 | 5.713 → 5.637 | 10.843 → 9.469 | 9 → 0 | −0.029 | 18 / 32 |
| Backspace only | 263 | 5.876 → 5.780 | 14.190 → 7.057 | 8 → 0 | −0.239 | 14 / 32 |
| HTML after short PDF | 712 | 5.801 → 5.871 | 35.678 → 8.239 | 59 → 0 | −0.055 | 18 / 32 |
| Full PDF | 1,146 | 7.206 → 5.959 | 19.265 → 7.866 | 171 → 1 | −1.933 | 0 / 12 |
| HTML after full PDF | 268 | 5.750 → 5.776 | 34.661 → 7.484 | 21 → 0 | −0.002 | 6 / 12 |

**Only while both launches were still exporting** did the pooled short PDF sustained p50 and Return p95 improve. The earlier completion cuts off the interval where the candidate regresses. At the fixed 1,880 ms deadline, 24 of 32 pairs were slower and p50 rose from 8.968 to 11.814 ms. At 1,960 ms, 29 of 32 were slower, p50 rose from 10.755 to 16.799 ms and 4 → 20 inputs reached 16 ms. The [fixed horizon](#what-happens-beyond-the-earlier-completion) remains part of the no-regression assessment.

In the shared active interval for the short PDF, queued p95 fell from 6.160 to 2.105 ms and time from dispatch to the display request fell from 7.473 to 6.609 ms at p95. Median hosted time rounded to 4.518 ms on both arms. Median host CPU increased from 4.331 to 4.420 ms. Return alone had a 0.027 ms increase in hosted median.

I resampled 10,000 [whole adjacent launch pairs](../evidence/2026-12-21-export-diagrams-and-input/comparison/directions.tsv) per size to describe variability. The short PDF due p95 difference was −4.500 ms (percentile bounds −7.235 to −2.767 ms). Return p95 differed by −1.374 ms (−6.664 to −0.041 ms). Pooled median differences are less stable. The short PDF difference was −0.103 ms (−0.356 to +0.208 ms) before rounding the individual medians. Return medians rose in 18 of 32 pairs. HTML median differences were +0.070 ms after the short PDF (−0.105 to +0.201 ms) and +0.026 ms after the full PDF (−0.349 to +0.348 ms). HTML Return after short PDF rose from 5.793 to 5.992 ms at p50. The descriptive intervals cannot certify equivalence. All observations share a machine, and no margin or exemption was added.

### First publication, total cost and late keys

The [ready-to-finish interval](../evidence/2026-12-21-export-diagrams-and-input/comparison/finish.tsv) for each process's first file fell from a median of 40.432 to 2.418 ms on the short PDF and 96.233 to 5.365 ms on the full PDF. All 44 first writes on main took at least 16 ms. All 44 candidate intervals took under 7 ms, including waits for the one-time preparation. The longest candidate interval after a first HTML artifact in the same process was 10.882 ms.

The [per-series median end-to-end differences](../evidence/2026-12-21-export-diagrams-and-input/comparison/costs.tsv) with input were +45 to +135 ms for short PDF and −8,201 to −7,686 ms for full PDF. The following HTML export took 400 to 623 ms longer. The second export without input cost an extra 353 to 421 ms for short PDF, saved 7,890 to 8,554 ms for full PDF and cost an extra 394 to 582 ms for HTML. This comparison combines process isolation with the earlier macOS 27 [windowless capture change](2026-12-20-export-render-and-typing.md#what-the-extra-webkit-reply-changes).

The [complete late-event list](../evidence/2026-12-21-export-diagrams-and-input/comparison/overruns.tsv) contains 645 late events on main and six on the candidate. Five candidate Return events had a 1,640 ms deadline during short PDF, after their main counterparts had finished. Two deadlines landed inside the publication interval. Three preceded the artifact callback by 17.814–26.326 ms. Handlers took 13.082–21.340 ms of wall time with at most 1.231 ms of handler CPU. The diagnostic evidence is consistent with a synchronous cursor wait near process exit. There is no per-call tracing in these measured products. The remaining Backspace, at 2,040 ms in full PDF, took 28.843 ms. It waited 20.876 ms to begin and used 7.967 ms after dispatch, about six seconds before the ready callback. The record cannot assign that scheduling delay to the writer.

Neither the paired p95 nor the E9 criteria replace physical key-to-screen measurement. Preserve the strict 16 ms limit and the no-regression rule. The comparison resolves the specific pooled short PDF signals, but the late events, variable medians and idle controls preclude a general latency sign-off.

### What happens beyond the earlier completion

The [fixed horizon follow-up](../evidence/2026-12-21-export-diagrams-and-input/comparison/horizon.tsv) uses keys already present in the logs. I added it after identifying those five Return events. It is separate from the original paired comparison. All 32 launch pairs recorded at least 32 keys from 40 through 2,520 ms. For that fixed interval the median fell from 6.610 to 6.326 ms, p95 fell from 36.061 to 18.094 ms, and the count reaching 16 ms fell from 154 to 99 of 1,024.

After omitting only the first two events, **sustained p95 rose from 17.984 to 18.171 ms**, and 90 → 99 of 960 events reached 16 ms. The median fell slightly from 6.432 to 6.392 ms, but the median paired event difference was +0.084 ms. At 1,640 ms, 0 → 5 Return events reached 16 ms. At 1,960 ms, 4 → 20 reached 16 ms. While neither arm was still exporting, the median was 11.366 → 12.877 ms and 73 → 94 of 367 inputs reached 16 ms. The earlier finish therefore changes what the active-only statistics describe. Keep these records when assessing the no-regression gate.

Resampling the same 32 launch pairs 10,000 times with seed 396 gave a central 95% range of −0.512 to +0.920 ms for the sustained p95 change and −9 to +26 for the change in the count at or above 16 ms. The observed changes were +0.187 ms and +9. For all 32 keys the corresponding p95 change was −17.966 ms with a range of −23.479 to −12.430 ms. Variation between launches makes the much smaller sustained changes less certain. It does not demonstrate parity.

### Per-deadline and completion checks

An independent review identified the extent of the selection effect.
[Replay the signs and completion windows](../evidence/2026-12-21-export-diagrams-and-input/comparison/schedule.tsv).
Each deadline compares the same scheduled action in 32 launch pairs. At
1,960 ms the paired median increase was **5.684 ms**. Of 32 pairs, 17
crossed from under 16 ms to at least 16 ms, and one crossed the other
way. All eight blocks of four pairs had a positive median difference.
The two-sided sign probability is 0.00000256 before adjustment and
0.0000767 after Bonferroni adjustment over the 30 sustained deadlines.
The corresponding conditional test on discordant late events gives
0.000145 and 0.00435. These are exploratory calculations. Correlation
between launches on the same machine can make the probabilities too small.
At 1,880 ms the adjusted sign probability is 0.210. At 1,640 ms the five
newly late keys have an unadjusted discordance probability of 0.0625.

The same script groups each launch by its own ready and finish callbacks,
in 100 ms bins from 200 ms before through 600 ms after each mark. In the
first 600 ms after finish the candidate had higher per-launch medians in
31 of 32 pairs. The median paired increase was 4.001 ms. The pooled p50
was 6.838 → 11.897 ms, p95 was 17.419 → 19.021 ms and the late count was
21/246 → 47/240. These relative intervals have different numbers of keys.
They supplement the identical scheduled deadlines. The host verifies
exit before delivering the artifact. The unmodified comparison has no
separate timestamp for the child's termination handler.

### CPU time after the export

The [thread counters](../evidence/2026-12-21-export-diagrams-and-input/diagnostics/cores.tsv) explain why the fixed interval needs its own check. In 120 diagnostic launches, I kept the same 30 scheduled keys per launch for the short PDF and its idle control. I counted which core type accounted for more main-thread time between dispatch and the display request. These are time shares. The cycle-based after-idle rule still requires separate measurements.

| Return sample | Keys | Due median (ms) | Handler (ms) | Update after handler (ms) | Text view layout (ms) | Instructions (millions) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Active export, performance majority | 1,111 | 5.345 | 0.908 | 3.509 | 1.470 | 22.339 |
| At least 140 ms after finish, performance majority | 66 | 6.123 | 0.920 | 3.585 | 1.553 | 22.345 |
| At least 140 ms after finish, efficiency majority | 509 | 15.128 | 2.828 | 11.184 | 5.054 | 22.465 |
| Idle, efficiency majority | 1,762 | 15.974 | 2.886 | 11.400 | 5.572 | 22.252 |

The columns are separate medians. Layout is part of the update. The replay also covers Backspace and the first 140 ms after completion. Return uses a similar instruction count across phases. Later slow samples spend most of their time after the handler. Their median cursor call was 0.107 ms, so the cursor wait seen near process exit cannot explain the whole tail. The diagnostic runs correlate timings and CPU use. They cannot tell which cores executed the uninstrumented comparison, or assign scheduling decisions to any one change.

I separately tried reducing TextKit's prefetch area through a forwarding viewport delegate. On the same 1 MiB file, the original implementation used median 22.977 million instructions at the top and 25.250 million near the middle. Even the narrowest tested band used 23.925 and 213.135 million instructions. The delegate itself changed the workload. The test covers 20 launches with two repetitions per position and mode, using idle input. I discarded this approach. The shipping text view and its scrolling behavior are unchanged.

In a separate test with 12 launches for each of 11 minimal child programs, polling only the test process's own window took at least 16 ms during shutdown for 3 of 12 simple WebKit page loads, and 2 of 12 PDF captures. No Foundation-only or AppKit-only control crossed that threshold in this sample. This is a window system observation in a different executable. It establishes that a completed PDF or a destination write is unnecessary for a slow window query. It does not identify a private API or a specific subsystem as the cause.

### Timing relative to the end of a short export

The 960 sustained deadlines in each arm split into three groups. During both exports 17 → 0 reached 16 ms. While only one was still active the count was 0 → 5. Once both finished it was 73 → 94. The five late events in the middle group had a median 4.953 ms of CPU time on the host main thread and 15.270 ms of additional elapsed time between dispatch and display. Once both exports finished, the 94 late candidate events used a median 15.881 ms of main-thread CPU and 0.457 ms of additional time. Optimizing the synchronous file write alone cannot account for these late keys.

I also aligned the same samples with the end of their own operation. The unmodified comparison supplies every timestamp, including those outside the active window. The alignment changes which absolute deadlines fall in each row. Do not treat the rows as matched deadlines or replace the fixed-window results with them.

| Time after finish | Main inputs | Candidate inputs | Main ≥16 ms | Candidate ≥16 ms |
| --- | ---: | ---: | ---: | ---: |
| 0 to <160 ms | 64 | 64 | 0 | 0 |
| 160 to <320 ms | 64 | 64 | 0 | 14 |
| 320 to <480 ms | 64 | 64 | 4 | 21 |
| 480 ms or later | 219 | 176 | 69 | 59 |

From 160 to 320 ms, median CPU time was 4.333 → 10.340 ms. At or beyond 480 ms it was 12.132 → 12.133 ms. This describes a transition in the observed workload. No CPU placement is inferred from elapsed time alone. See the [stage totals](../evidence/2026-12-21-export-diagrams-and-input/comparison/phases.tsv) and their [replay](../evidence/2026-12-21-export-diagrams-and-input/comparison/phases.py).

### Editor work before and after display

The original [highlighting ablation](https://github.com/w3d-su/plainsong/blob/2d7fdfb00d3c4b4a3db8f5e26372a09854e63bc7/docs/perf/2026-12-14-editor-ablation.md) found that reducing deferred work could slow the next immediate input. To check for the same effect here, I ran separate instrumented disposable builds with the same 1 MiB English source, Return and Backspace sequence at 80 ms and a second position near the middle of the document. These tests used the editor from the integration with `5afbfd3f`. Each group covers 32 fresh hosts in eight blocks of four. All controls and treatments kept the regular text view's layout pass. The comparison includes every 30-key sustained sequence after the initial pair. Timing begins at the scheduled deadline and ends at display request completion. No selection or viewport difference was observed at the sampled checkpoints.

The first test compared the original sizing, sizeToFit, the usage bounds alone, and estimating the last text segment before layout. At the middle, sizeToFit raised median instruction count through the display request from 25.917 to 32.389 million. Estimating the last text segment lowered the count but raised top-of-document p95 from 19.707 to 20.426 ms. The second test compared where to make that estimate. It includes counters between display requests, with a check that both parts add up to the complete 32-key interval.

| Position and height estimate | Million instructions through display | Million per key including between inputs | p95 (ms) | ≥16 ms / 120 |
| --- | ---: | ---: | ---: | ---: |
| Top, existing layout | 23.022 | 48.125 | 20.478 | 36 |
| Top, final segment after edit | 21.623 | 47.042 | 19.950 | 38 |
| Middle, existing layout | 25.310 | 155.529 | 18.227 | 25 |
| Middle, final segment after edit | 23.759 | 153.577 | 20.463 | 26 |

The first instruction column is a per-event median. The second is the median of per-host totals divided by 32. It includes probe overhead outside the key interval. The lower instruction totals failed to improve the timing distribution at both positions. No size override was added.

### Reducing highlight writes

In another 32 launches I tried trimming equal prefixes and suffixes from
the attributed range. At the top of the document this reduced the median
write volume across 32 edits from 66,320 to 16 UTF-16 code units. Total
main-thread instructions per key including work between keys fell from
48.206 to 35.880 million. At the middle they fell from 155.175 to 52.199
million. The corresponding median time from the deadline to the display
request rose from 9.594 to 15.660 ms at the middle. Late inputs there rose
from 22 to 57 of 120. I kept the original highlight code.

## Test history

The initial full `make -k test SHARED_PACKAGE_BUILD=1 TEST_PACKAGES_JOBS=1` exited 2 after the UI runner timed out enabling automation. The Xcode action exited 65. The other suites passed, including the 160-graph test and the 51-page acceptance case. The UI-only retry passed all 31 cases. A new full invocation with both acceptance flags enabled exited 0. The named outcomes matched across the two App and Performance runs and between the two completed UI runs.

The [clean repeat](../evidence/2026-12-21-export-diagrams-and-input/runtime/tests.json) passed 3,363 XCTest cases and 305 front-end cases, with 32 skips and no failures. There were 419 runtime warnings, including 294 about SceneStorage and 31 about the SwiftUI environment. The two export-related environment warnings match the previous set. The export and Print subset passed 159 cases in 23 suites. Three tests requiring a configured print destination skipped. The repeat generated 51 of 51 planned pages without scaling on the 1 MiB acceptance fixture in 5.53 seconds. The combined HTML, PDF and two Print preparations for 160 diagrams took 11.066 seconds. The test checks all labels for every operation. It does not send a physical print job.

## Release packaging and source checks

The [format and build record](../evidence/2026-12-21-export-diagrams-and-input/runtime/quality.json) ties the cold comparison to the formatted PR tree `abcdb0ca43b9c225afae7abef499412748eb7e7a` and its integration `39ea9e70fccf3e191309a761ccbcf52a13f2f6bf`. The only change to production and test sources between those snapshots and the cold run was four Swift comment markers above the one-time preparation task. I verified the same diff independently in both trees. A separate format run left the changed source intact. Four unrelated lint autocorrections in the disposable checkout were discarded. Lint reported 472 violations and zero serious violations. TypeScript type checking and the regenerated preview bundle passed. CI tooling passed 81 tests with one skip, iOS tooling passed 59 with five skips, and all four signing checks passed.

The [ad hoc Release package](../evidence/2026-12-21-export-diagrams-and-input/runtime/release.json) contains both arm64 and x86_64 code for the app and renderer. I checked the embedded background-only flag on both slices, entitlements, symbol UUIDs, minimum system version, the weak import on the UTF-8 validation path and strict code signatures. The verified disk image contained the same 106 files and links. The helper occupies 4,037,216 bytes. Developer ID verification correctly rejected the ad hoc helper. This machine had no valid signing identity. Distribution signing with trusted timestamps, notarization, stapling and Gatekeeper assessment of a distribution build remain open.

## Release app on the desktop

I tested a separately identified ad hoc copy of the universal build to keep file access grants and restoration state isolated. The outer identifier and signature differ. The executable's arm64 text section, entitlements, JavaScript and complete renderer match the verified build. Accessibility actions drove the public File menu and the system Open and Save panels. The [saved results](../evidence/2026-12-21-export-diagrams-and-input/runtime/desktop.json) include file digests, page geometry, control names and timings. These times start at the action to press Export and include controller overhead and filesystem polling.

| Numbered diagrams | HTML seconds | PDF seconds | PDF rows per page | Boxes | Connectors |
| ---: | ---: | ---: | --- | ---: | ---: |
| 160 | 3.146 | 3.169 | 114, 46 | 480 | 320 |
| 320 | 4.906 | 5.808 | 114, 120, 86 | 960 | 640 |

Both HTML documents contained the full set of SVGs. The PDF checks covered the text, page boundaries, shapes and lines on every page. Print uses its own paper layout. The 160-diagram Print panel showed 19 pages three times. The first invocation prompted for local network discovery. I cancelled that panel and declined discovery for this isolated copy. Repeating Print twice then took 3.528 and 3.198 seconds to show the panel. Both were cancelled. There was no physical print or spooled job.

I reopened the local workspace through the folder picker, selected the image fixture from its sidebar, and exported HTML and PDF first within the grant and then to the parent directory via the Save panel. All four files preserved the original image and the link to a file in the workspace. The link leaving the workspace produced a placeholder. Each rasterized PDF had 28,672 red and 28,672 green pixels, with no blue pixels from the outside file. This tests the sandbox and the Powerbox grant on a local home volume. It does not cover a distribution identity, cloud provider or removable volume.

## Integration after main advanced

After the first comparison, main advanced from `5afbfd3f` to `2d7fdfb00d3c4b4a3db8f5e26372a09854e63bc7`. This included changes to math commands, local test tooling, iOS and preview checkboxes. PR #396 was still at `489175a4`. I retained the first data and used a separate series for the new baseline. The two sets have different main revisions and are never pooled together.

The only merge conflict was generated `App/Resources/preview/bundle.js`. The resolver verified the base, main and PR blobs before accepting it. The TypeScript code and tests merged without manual edits. In an initial projected checkout I omitted the common Fixtures directory and Swift bridge source. Eight front-end test files failed to load and 197 tests passed. Restoring both inputs fixed the projection. Type checking and all 306 tests then passed. I rebuilt all 25 resources twice in each successful projection and verified that the only file changed from the raw merge was the conflicted bundle. The integrated bundle SHA-256 was `aff3a24e579b28e3e7d709f72ba091a3c09b855afe817125571b0e0b77e5f13e`. Both the checkbox change and the export path are present. The PR-only build retains its own generated bundle.

### Second cold comparison

I restarted the full [88-launch comparison](../evidence/2026-12-21-export-diagrams-and-input/comparison2/) after main moved to `2d7fdfb0`. The helper in this round still accepted provisional image loads. The integrated tree was `2e3cc6515de8b96eea4ac9abaa0a11f84c22339e`. This is a separate intermediate result. The entry rules, 38 Swift input files, 1 MiB editor, action order and load checks were unchanged.

| PDF time from deadline to display request | Keys per arm | Main p50 → integrated p50 (ms) | p95 (ms) | At least 16 ms |
| --- | ---: | ---: | ---: | ---: |
| Short, both active after the first two keys | 539 | 5.588 → 5.708 | 15.000 → 7.616 | 26 → 0 |
| Short, all first 32 positions | 1,024 | 6.527 → 6.400 | 36.018 → 18.337 | 173 → 119 |
| Full, both active after the first two keys | 1,125 | 6.914 → 5.593 | 19.180 → 7.311 | 158 → 1 |

For the first write of each short PDF, the [ready-to-finish interval](../evidence/2026-12-21-export-diagrams-and-input/comparison2/finish.tsv) had a median of 39.95 → 2.34 ms. All 32 control launches exceeded 16 ms in that interval. The largest integrated interval was 7.554 ms.

The [fixed sequence](../evidence/2026-12-21-export-diagrams-and-input/comparison2/horizon.tsv) of 960 sustained keys still had 110 → 119 late events. In the first 600 ms after each launch finished its export, the higher median fell on the integration in 30/32 launch pairs. The median change was +5.336 ms. Pooled late events were 13/235 → 57/239. At the [1,960 ms deadline](../evidence/2026-12-21-export-diagrams-and-input/comparison2/schedule.tsv), 27/32 pairs were slower and 3/32 → 17/32 exceeded or equaled 16 ms. The individual shift at this deadline and the change in late-event frequency both survived the same adjustment over the 30 sustained deadlines. The short PDF still fails the no-regression test.

### Separate thread measurements

I ran another 32 hosts with a test-only counter probe, 16 on each side. Both sides used the production sources of this second comparison. I captured main-thread instructions, cycles by core type and CPU time before and after the input handler and between updates. The control and integrated products used the same instrumented harness. These additional launches have their own results and are excluded from all formal aggregates.

| First 600 ms after short PDF completion | Keys | Efficiency-core majority | Median million instructions | Main CPU median (ms) | Deadline to display median (ms) | At least 16 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Main | 118 | 36 | 22.301 | 4.709 | 6.561 | 6 |
| Integrated | 119 | 69 | 22.386 | 9.474 | 12.138 | 21 |

In the first 160 ms after each completion, all 64 updates ran predominantly on performance cores and finished within 16 ms. In the next 160 ms the efficiency-majority count was 1/32 → 23/32. For performance-majority samples over the full 600 ms window, median total time was 5.862 → 5.858 ms. For efficiency-majority samples it was 12.028 → 14.236 ms. The 1,960 ms deadline had 10 → 15 efficiency-majority samples out of 16. This is evidence of an earlier shift in execution and CPU time. It cannot attribute that shift to a specific OS scheduling decision. There was no change to process priority or event delivery in these measurements.

### Probing view updates

I separately compared skipping redundant marked-text cleanup, changing the redraw policy and disabling the current-line background. Each group used 32 launches across four configurations in a balanced order. With the editor at the top of the document, their respective p95s were 19.747, 20.919 and 19.380 ms against 19.633 ms. Disabling the background also raised Return p95 from 19.872 to 22.462 ms. No change shipped.

A separate lower-bound control drew no fragment views at all. It left a p95 of 17.099 ms at the top of the document. Rendering the text on one sheet or in reusable cells instead produced p95s of 19.060 and 20.069 ms. All three controls used a forwarding viewport delegate. Each cost more than 200 million instructions through the display request near the middle, versus 25.264 million in the stock editor. The forwarding delegate also changed results in the previous viewport experiment. Those numbers cannot isolate an individual drawing primitive. None of these controls is part of the shipping editor.

### Publication and the end of the child process

I instrumented the second integration with the local review fixes in an isolated build. I recorded monotonic timestamps on the I/O queue, the termination callback, the Foundation preparation task and the main actor. The test collected thread counters at input, return from the handler and display. It printed stage timestamps only after the original short PDF burst and retained all 32 deadlines in each host. These 16 additional cold Release launches only measure the candidate. They are excluded from the paired results.

| Interval | Median (ms) | Maximum (ms) |
| --- | ---: | ---: |
| First ubiquity query on a background task | 23.510 | 34.402 |
| Synchronous writer | 2.565 | 9.252 |
| Host received the verified artifact to completion | 2.723 | 9.391 |
| Child exit notification to completion | 2.927 | 9.711 |

The query started during renderer startup. It finished before publication in all launches. The main-thread writer no longer showed the cold query cost in this test. The longest synchronous write is still relevant to an individual frame.

| Scheduled time relative to short PDF completion | Keys | Efficiency-core majority | At least 16 ms | Deadline to display p50 / p95 (ms) |
| --- | ---: | ---: | ---: | ---: |
| Last 200 ms before completion | 41 | 0 | 0 | 5.661 / 7.148 |
| First 160 ms after completion | 32 | 0 | 0 | 6.049 / 8.839 |
| 160 to <320 ms after completion | 32 | 22 | 6 | 12.100 / 19.744 |
| All 600 ms after completion | 119 | 70 | 26 | 11.879 / 18.298 |

Seven of the 16 Return events at 1,960 ms reached 16 ms. Fifteen had a majority of their main-thread cycles on efficiency cores. The slowdown occurs well after the writer and the exit callback have returned. It needs a separate explanation from the occasional synchronous wait in the cursor call near exit. The diagnostic archive includes the per-key counters, stage timestamps and executable replay of the table in `completion-first`.

## Release E9 before the added cancellation checks

I ran the [same workload files](../evidence/2026-12-21-export-diagrams-and-input/typing/) on the PR snapshot and its integration with main. Each build used the public script with the default admission load of 6 and 16 interleaved paired rounds for each product and scenario. The figures use whole rounds for all 10,000 bootstrap resamples. The thresholds and the split between cancellation and continued typing are unchanged from the [previous local proposal](2026-12-20-export-render-and-typing.md). Maintainer acceptance of the workload split remains open.

| Build | Edited document | Output | G0/G1/G2 | First p95 | Control p95 | G1 upper | Active inputs | Due p95 | Due ≥16 | Due max |
| --- | --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| candidate | Same | HTML | P/P/P | 6.329 | 24.573 | -11.075 | 16 | 7.810 | 0 | 7.810 |
| candidate | Same | PDF | P/P/P | 6.037 | 32.103 | -8.996 | 16 | 7.697 | 0 | 7.697 |
| candidate | Second | HTML | P/P/P | 6.316 | 21.972 | -3.814 / -3.709 | 273 | 7.239 | 0 | 8.531 |
| candidate | Second | PDF | P/P/P | 6.013 | 20.361 | -6.377 / -5.859 | 875 | 7.382 | 0 | 9.977 |
| integrated | Same | HTML | P/P/P | 5.453 | 20.258 | -5.389 | 16 | 7.343 | 0 | 7.343 |
| integrated | Same | PDF | P/P/P | 5.890 | 18.188 | -6.951 | 16 | 7.969 | 0 | 7.969 |
| integrated | Second | HTML | P/P/P | 5.403 | 16.182 | -4.292 / -3.375 | 252 | 6.948 | 0 | 8.208 |
| integrated | Second | PDF | P/P/P | 6.039 | 18.162 | -5.592 / -5.743 | 881 | 6.791 | 0 | 9.926 |

P denotes a pass and F a failure. Times are in ms. First p95 and G1 use the hosted update interval. Control p95 is the corresponding control for the first key in same-document tests. For second-document edits the corresponding control stratum includes indices 0–9. G1 upper gives the upper bound on the change in median, with the second number covering sustained keys from index 10. Due includes dispatch delay. Each build cancelled 32 obsolete exports without producing a file and committed 32 valid exports while a second document received input. The earlier PDF exception does not apply to these results.

### First three keys following cancellation

I replayed the [original same-document input records](../evidence/2026-12-21-export-diagrams-and-input/retrospective.tsv) for positions 1, 2 and 3 as a separate check. This covers the reviewed head and the first local repair from December 20, plus the first December 21 candidate and its integration. Each row includes 16 complete rounds and 48 keys for one product. None of the 384 post-cancellation updates reached 16 ms. The eight p95 values ranged from 5.012 to 7.507 ms. All eight passed the additional whole-round median and over-budget share criteria. These are retrospective calculations. They do not change the historical exit codes. The revised runner checks this stratum directly.

### Checking the same hosted cases on the first integration

The first integrated App run selected 151 passing and three skipped tests. The name comparison found seven missing tests in `ExportPDFMechanismSpikeTests` and one in `ExportPDFPaginationDesignStopTests`. Running all 23 suites directly from the generated test plan found all 162 cases, but the three offline tests skipped because that command did not start the HTTP recorder. I then used `Scripts/run-hosted-tests.sh` with its loopback recorder, the complete list of suites and the same Debug binaries. All 159 passing and three skipped outcomes now match the full build by suite and test name. The only remaining skips require real Print. The 160-diagram HTML, PDF and repeated Print preparation case completed in 10.625 s in that run. There were two runtime warnings.

The [test record](../evidence/2026-12-21-export-diagrams-and-input/runtime/tests.json) preserves each selection and the final cross-check. The separate integration PreviewKit run had 280 passes and three skips. The two iOS 27 simulator runs passed 13 and 39 cases. This covers the first integration on `5afbfd3f`, before the subsequent review fixes.

### Coalescing visible range notifications

In a separate diagnostic, I combined the requests to read the visible range while an edit was in progress. I compared a single call on the next main queue turn, a single display link callback with a 20 ms fallback, and unchanged reporting. Each of the six possible orders ran twice. The frame version delivered 1,074 updates for 4,320 requests, including 28 fallbacks. The main queue version delivered 1,080 for 4,320. This reduced calls but left the post-export shift in place.

| Visible range reporting | 30 sustained PDF keys per launch p95 (ms) | First 600 ms after completion p50 / p95 (ms) | At least 16 ms in those 600 ms | Efficiency-majority in those 600 ms |
| --- | ---: | ---: | ---: | ---: |
| Existing | 17.602 | 12.308 / 18.667 | 21/89 | 52/89 |
| Next display callback | 19.110 | 12.590 / 20.871 | 22/92 | 52/92 |
| Next main queue turn | 18.172 | 12.174 / 19.360 | 23/92 | 55/92 |

These 36 launches are separate from acceptance. A local directory inventory overlapped the end of the final block. I retained all blocks. Neither approach was adopted.

### Lifetime of the actual renderer's page

A follow-up used weak references inside the instrumented renderer, with simultaneous window queries and typed and untyped exports of both formats. I ran 36 fresh hosts, one per mode at each of six initial offsets. Each host made four exports. All 144 children had released both the controller and its web view by the time the render routine returned to the caller, including the stock mode. They were still absent at exit.

| Diagnostic variant | Children | Longest window query ≥16 ms | Active keys ≥16 ms | Cursor calls ≥1 ms overlapping a slow query |
| --- | ---: | ---: | ---: | ---: |
| Normal | 24 | 16 | 3/298 | 17/18 |
| Explicit autorelease pool | 24 | 16 | 0/293 | 17/19 |
| Release before sending the bytes | 24 | 14 | 0/298 | 11/13 |
| Release first, with pool | 24 | 18 | 1/297 | 19/26 |
| Separate exit by 260 ms | 24 | 5 | 0/335 | 15/20 |
| Separate exit, with pool | 24 | 6 | 0/337 | 15/16 |

This counts each child's longest independent window query overlapping the interval from return to 45 ms past the exit mark. It is a diagnostic for window service availability, not a measured keystroke. An overlap also does not identify the resource the window service was waiting for. None of the immediate release strategies eliminates long queries. The deliberately delayed children changed the interval and the number of active keys. The production app has no added exit delay and still checks termination before publishing. See `lifetime` in the diagnostic archive.

### Scheduling layout during typing

I ran 32 editor-only hosts across two positions. At the top, Return p95 was 20.623 ms in the control, 22.316 ms with an immediate layout on edit, 21.577 ms with layout in the representable update and 21.102 ms when disabling implicit Core Animation actions during layout. At the middle, those values were 20.086, 21.597, 21.525 and 20.840 ms. No measured geometry differences appeared. The runs included periods of higher machine load. They do not qualify for the release comparison. None of these options changed the editor.

## Follow-up correctness tests

The [focused test receipt](../evidence/2026-12-21-export-diagrams-and-input/runtime/focused.json) records failures separately from the re-runs. I added a synchronous completion with zero time left. It completed version 1 before the change. It now fails with `timeout`. The dispatch and callback share a monotonic deadline. The 36 selected PreviewKit tests passed, including that regression.

The local Xcode driver initially passed the jobs option twice. The full app scheme in Release then tried to compile unrelated tests that refer to Debug-only hooks. Switching to the PerformanceTests scheme exposed an unsigned partial app test bundle left by the failed build. I moved that incomplete bundle into the failure record and kept the logs. All four Release statistics tests passed. The Debug run used the app test host. The large-image and diagram options were on. One of 44 tests failed two source-presence checks in the first run. The repeat passed 44/44 with no skips. Type checking, 305 front-end tests, six gate verifier tests and two deterministic preview builds passed. The local linter reported 472 warnings and no serious violations.

### Text in the multilingual control

The new test compares a sandboxed worker PDF with the same document exported in the app. It checks the page count, dimensions, ink and every rendered pixel, then compares the extracted UTF-8 bytes. The first run reported missing Chinese and Japanese phrases even though the two pages matched. PDFKit and PDFium both returned U+2F42 in place of U+6587 (文) and U+2F47 in place of U+65E5 (日) from an independent Release export. The page showed the right glyphs and HTML preserved the original code points. The test permits only those two mappings in the extra source-presence assertion. The byte and image comparisons use the unmodified results. The change does not fix the underlying text extraction difference. Searching or copying exact text can still be affected.

### Where the PDF pages are joined

As an isolation test I kept the capture in the renderer and moved the same Core Graphics page join into the app's worker queue. The test sent a counted set of pages over its private test protocol. Both variants required EOF, successful exit, a valid page count, matching page scales, a parsed result and valid media boxes before publication. The variants began the join immediately after reading the pages or after also checking termination. Both performed roughly 229 ms of join work in the parent.

| Join location | Median completion (ms) | First 600 ms p50 / p95 (ms) | At least 16 ms | At 1,960 ms, efficiency-majority |
| --- | ---: | ---: | ---: | ---: |
| Renderer | 1,589.983 | 12.327 / 20.645 | 25/94 | 12/12 |
| Parent after EOF | 1,563.728 | 11.960 / 19.794 | 23/92 | 12/12 |
| Parent after exit check | 1,575.614 | 11.106 / 18.951 | 15/91 | 11/12 |

The latter had fewer misses in this small comparison. Its paired 1,960 ms median was only 0.091 ms faster, with six improvements and six slowdowns. Its largest delay at that position was 41.464 ms. Moving PDF parsing and drawing across the process boundary would require trusting and retaining more intermediate data. I kept the final join inside the renderer.

The diagnostic contains 12 three-way blocks. One interrupted block is archived separately. The first attempt missed the arming time of idle position 17 after the preceding key took 95.093 ms. I retained both launches of that incomplete block and repeated the entire block. During the repeat the next launch was held before starting at a one-minute load of 14.76. No measurement took place for that launch until load fell back within range. All of this is outside the formal series.

### First destination lookup versus the later slowdown

I held the helper, write and actual destination checks fixed across 12 more three-way blocks. The negative control made the very first temporary directory query synchronously on the main actor after capture. Another variant delayed starting background preparation until after the artifact was ready. The candidate overlaps that work with rendering.

| First temporary directory query | Publication p50 / maximum (ms) | Publication ≥16 ms | Synchronous write p50 (ms) | Post-export 600 ms median (ms) | Efficiency-majority at 1,960 ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| During rendering, background | 2.699 / 3.787 | 0/12 | 2.582 | 11.060 | 11/12 |
| At readiness, background | 30.481 / 34.685 | 12/12 | 1.967 | 12.584 | 11/12 |
| At readiness, main actor | 29.687 / 47.627 | 12/12 | 2.118 | 11.347 | 12/12 |

The start time matters even if the query runs in the background. Reinstating the synchronous stall also failed to preserve the earlier performance-core share. The candidate retains background preparation with per-waiter cancellation. The numbers measure local storage, with no coordinated iCloud drive involved.

### Keeping the binary constant while changing the render location

I switched the short PDF path in the same instrumented binary across 12 balanced blocks of three fresh hosts. The in-app control reused the Print-style offscreen controller. Both in-app variants ran the same planner, captured all pages and completed publication. One ran the cold temporary URL query synchronously at readiness. The other overlapped it with rendering, as the separate process does.

| Variant | First two keys p95 (ms) | First two ≥16 ms | Sustained while active p50 / p95 (ms) | First 600 ms after finish p50 / p95 (ms) | ≥16 ms in those 600 ms | Efficiency-majority in those 600 ms | ≥16 ms at 1,960 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Separate process, early query | 7.046 | 0/24 | 5.805 / 7.200 | 12.258 / 18.812 | 20/92 | 57/92 | 6/12 |
| In app, early query | 113.458 | 24/24 | 5.527 / 10.759 | 6.423 / 13.238 | 1/89 | 25/89 | 0/12 |
| In app, synchronous query | 115.323 | 24/24 | 5.680 / 8.602 | 6.356 / 11.629 | 0/91 | 22/91 | 0/12 |

In both in-app variants, startup delayed even scheduling the second key in every launch. We retain each one as a miss from the original deadline. The controller factory alone took a median 90.735 and 96.567 ms. The median publication intervals were 2.284, 4.535 and 25.726 ms in table order. Thus the post-completion effect tracks the choice of render path even with early background preparation in both arms. This comparison cannot isolate an OS scheduling decision. Returning the renderer to the main process would restore the cold stall.

This diagnostic kept the same events after rejecting a parser assumption about scheduling. Two early records were replayed from the original logs. Another log contained a complete marked event adjacent to a system message. The parser now terminates at the explicit sample marker. The other keys match. One scheduled launch did not start at load 15.28 and ran later under the original limit. No captured inputs were dropped. The formal harness is unchanged.

### Scope of the interaction in the hosted test

I tested two process activity declarations for actual asynchronous highlighting after local edits in a separate 36-launch run. Each declaration ended when its request returned or was dropped. There was no idle timer. The app was not active according to AppKit at any of the 3,240 requests across all 36 hosts. An ordered test window and a first responder alone do not establish foreground interaction. This is an additional reason to keep physical typing separate.

| Activity for the edit | Active p50 / p95 (ms) | Active ≥16 ms | After completion through 600 ms p50 / p95 (ms) | At least 16 ms in those 600 ms |
| --- | ---: | ---: | ---: | ---: |
| Existing | 5.434 / 7.381 | 0/241 | 11.507 / 20.485 | 20/90 |
| User initiated, allowing idle sleep | 5.633 / 7.909 | 0/239 | 11.457 / 19.260 | 16/90 |
| User interactive | 5.699 / 8.096 | 2/240 | 10.508 / 19.253 | 17/91 |

The interactive variant was slower in 10 of 12 active comparisons. Its paired post-export medians split six each way. I discarded both variants. These diagnostics do not change any process or task priorities in the product. The recording was interrupted during the fifth block, before that host started the export. I kept the interrupted block separately and resumed from its start.

### Accounting for layout between keystrokes

I repeated the native delegate experiment with the forwarding object installed before scrolling, then after scrolling. Merely moving the installation did not remove the very high cost in the middle of the document. In that position the regular editor did a median 50.5 layouts over 32 inputs. With forwarding it did just 32. It spent about 224 million instructions per key through the display request instead of 25.214 million, and about five million in the following gap instead of 126.501 million. Layout work had moved into the next input.

A new diagnostic set `needsLayout` on the forwarding editor only after actual highlight attribute changes. Both variants returned to around 25 million instructions through display at the middle. The table includes all 30 sustained keys per position in four blocks at each position. The groups on each row had 120 inputs.

| Fragment presentation | Top p50 / p95 (ms) | Top ≥16 ms | Middle p50 / p95 (ms) | Middle ≥16 ms |
| --- | ---: | ---: | ---: | ---: |
| Original | 15.014 / 20.955 | 50 | 8.120 / 17.225 | 17 |
| Forward native delegate | 14.776 / 20.359 | 49 | 8.233 / 22.361 | 26 |
| One drawing surface | 13.257 / 18.584 | 14 | 8.217 / 16.676 | 10 |
| Reusable views | 13.705 / 17.470 | 22 | 6.772 / 19.593 | 20 |

The last two rows bypassed parts of the native rendering implementation. They are bounds on potential savings. Neither one reproduces all of the spell checking, attachment, interaction and accessibility behavior of the native view. The middle-position Return p95 worsened on both. The order of runs, archived events and calculations are in the `early` and `draw` folders of the diagnostic archive. The run was interrupted between blocks five and six of the latter and resumed without dropping a launch.

### Prefetch with highlight layout accounted for

Another 32 hosts retained native fragment views, with a forwarding delegate that requested either the original band, one eighth of the visible height, or no prefetch. On the top 120 sustained keys the p95s were 19.782, 19.140 and 18.533 ms versus 21.202 ms without the proxy. In the middle the corresponding p95s were 22.328, 21.633 and 22.869 versus 21.289 ms. Eliminating prefetch also changed the document geometry or scroll origin at every one of the 120 middle checkpoints. The change would affect scrolling. I kept the original behavior.

### Repeating the same layout inside a single call

A separate 32-host probe kept the native viewport bounds. In one arm it forwarded the first pass and skipped the second pass only while the ordered fragment identities and frames matched within one enclosing layout call. The four hosts per arm and position each produced 32 repeated passes. The checks found no mismatch in these samples. With this proxy, the 120 sustained inputs near the top changed from 20.576 to 19.662 ms at p95 and from 48 to 41 at or above 16 ms. In the middle they changed from 19.569 to 21.039 ms and from 19 to 23. The implementation has no demonstrated interaction parity or consistent tail gain.

Two deliberately incomplete controls skipped all delegate work or all drawing surfaces. Dropping all delegate work gave 11.895 and 12.680 ms at p95, with no usable editor display. Skipping surfaces while keeping the surrounding callbacks still gave 33.516 ms at p95 for Return in the middle. No delegate substitution ships.

### Highlight request and completion timing

In 12 balanced three-way blocks, starting the existing 20 ms delay from the request time instead of task entry improved isolated highlight timings. Across 384 idle inputs per arm the median time from key start to the end of attribute application fell from 41.033 to 30.183 ms. The number reaching 50 ms fell from 28 to 12. Across the 360 sustained idle inputs the corresponding typing p95 rose from 19.764 to 20.662 ms, with 125 versus 167 at or above 16 ms. At the 1,960 ms PDF deadline, six of twelve inputs in each arm reached 16 ms. A relative sleep with zero requested tolerance had seven. Across the first 600 ms after completion the three median input times were 12.748, 13.749 and 11.657 ms. None establishes a solution for both costs.

Each last edit can be torn down before the debounce fires. The record includes those 12 missing applications per arm. A layout following an application may also belong to later work. Neither attribute application nor that layout proves when pixels changed. The production scheduler and typing workload are unchanged.

### The same short PDF with a foreground editor window

I ran a separate test outside XCTest. Two ad hoc Release apps use unique identifiers and the same test-only AppKit entry point. Each creates the two app-bound editor windows in temporary directories and exports one short PDF using the production code. One case launches normally and the other without activation. The probe calls Return and Backspace directly on the test view. It does not post events to the operating system. Both arms use the 1,048,600-byte English editor, the 132,076-byte export, a 500 ms settle, the same 40 ms first deadline and 80 ms cadence. It omits the initial paced warmup, no-typing and HTML runs of the formal series.

The sources are the second main and integration trees. The integration also includes the subsequent review fixes and absolute callback deadline. Earlier completion experiments used the preceding diagnostic snapshot with the timer set up before dispatch, before the matching callback deadline check was added. Each of the 32 launches in eight balanced blocks returned seven pages and 160 omissions. The one-minute load at admission was 5.54–12.27. All 2,048 idle and export events had the intended first responder and a visible window. All 1,024 foreground events had an active app and key window. None of the background events did.

| Window and build | First two p95 (ms) | Remaining 30 p50 / p95 (ms) | ≥16 ms / 240 | After finish through 600 ms p50 / p95 (ms) | ≥16 ms in those 600 ms | At 1,960 ms p50 (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Foreground main | 101.331 | 5.794 / 12.399 | 1 | 5.844 / 12.244 | 0/61 | 10.367 |
| Foreground candidate | 6.117 | 5.539 / 11.030 | 0 | 5.993 / 12.213 | 0/61 | 5.513 |
| Background main | 83.545 | 5.591 / 14.994 | 9 | 5.979 / 12.173 | 1/62 | 9.326 |
| Background candidate | 6.997 | 5.893 / 16.435 | 15 | 11.027 / 19.225 | 8/59 | 14.696 |

Each main configuration missed arming two initial keys in time. The table keeps both misses. In the 160–320 ms interval after completion, efficiency cores accounted for the majority of main-thread cycles on 0/16 foreground inputs on both builds. In the background it went from 2/16 to 12/16. Over the full first 600 ms in the background, median main-thread execution time rose from 4.626 to 8.621 ms for about 24 million instructions on both builds. Median publication time went from 20.004 to 2.246 ms in front and from 20.192 to 2.512 ms in back. Foreground activation changes what this diagnostic observes. The small increase in the foreground post-completion median, larger background slowdown and missed idle deadlines remain in the record. This does not exempt the inactive host or establish physical typing latency.

### What a missing render timing means

The [coverage table](../evidence/2026-12-21-export-diagrams-and-input/timing-coverage.tsv) counts completed transfers separately from optional render diagnostics. The original two cold comparisons have 704 successful exports, all with a complete timing trace as required by the pinned measurement code. The earlier independent sandbox runs include eight successful 320- or 400-diagram exports with no optional render timing. The observer cleared by the two-second dispatch watchdog cannot measure that population. The end-to-end times include all successful cases regardless of that field. The controlled slow successes, stale reply and hard timeout remain separate checks.

## Release comparison after the review fixes

**Incomplete.** The launches of this third comparison and a Release E9 run with the added cancellation checks are not archived ([what is missing](../evidence/2026-12-21-export-diagrams-and-input/README.md#what-is-missing)). This section reports the checks that did finish and no third set of typing results.

The third build starts from draft `489175a492a57ec47fc6bf2f332014f70378c96f`. The PR test tree is `1380eda628ae3b5cf5d9e76472cdbb6a26b607d0`. Combining it with `2d7fdfb00d3c4b4a3db8f5e26372a09854e63bc7` gives tree `abaebf871e9d1fd18dd8b7eff3be1ef6e4ec5e8d`. This comparison includes both sides of the 15-second deadline check, the independent completion revision, the single source of export image reads and cancellable waiting for the first Foundation query. It includes none of the diagnostic changes to the editor, window focus, priority or process lifetime.

Only the generated preview bundle conflicted. Two builds from the merged TypeScript produced identical files. The unmerged and merged frontend suites passed 305 and 306 tests respectively. The [quality receipt](../evidence/2026-12-21-export-diagrams-and-input/runtime/release3-quality.json) links the PR and integration source hashes, both page bundles and the tool results. The CI, iOS tooling and signing-script suites passed 82, 59 and 4 tests, with 1, 5 and 0 skips respectively. Signature-tool tests use fixtures. There were 472 SwiftLint warnings and zero serious violations. Formatting in a disposable copy reproduced the same four unrelated fixes. They were excluded before measuring the reviewed sources.

### Compare both editors at the same post-export deadlines

I matched every scheduled position in the existing per-core diagnostics. All pairs in each partition stay in the comparison. A key counts as finished on both sides only if its deadline is at or after both observed completion times. This avoids comparing one arm during export to the other after export. It is an additional diagnostic and leaves the full window in force.

The 16 pairs of instrumented hosts on the second integration contributed 480 sustained positions. Both exports were active at 270 of them, only one was active at 15, and both had ended at 195. At the 270 active positions p95 fell from 17.598 to 7.902 ms, with 16 versus 1 deadline at or above 16 ms. The table splits all 195 later pairs by which type of core accounted for the majority of the main thread's measured cycles from handler entry through the display request.

| Main → isolated renderer | Pairs | Main p50 (ms) | Candidate p50 (ms) | Main → candidate ≥16 ms | Median paired delay change (ms) | Median paired CPU change (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Performance → performance | 42 | 5.557 | 5.777 | 0 → 0 | +0.459 | +0.199 |
| Performance → efficiency | 42 | 7.937 | 14.229 | 1 → 14 | +7.227 | +6.445 |
| Efficiency → performance | 19 | 13.761 | 8.995 | 6 → 1 | −4.494 | −4.629 |
| Efficiency → efficiency | 92 | 13.954 | 14.407 | 29 → 30 | +0.655 | +0.722 |
| All | 195 | 10.988 | 13.229 | 36 → 45 | +1.034 | +0.703 |

The 42 performance-to-efficiency pairs account for a summed 293.653 ms increase. The reverse transition contributes −84.517 ms. The sum across all 195 pairs is +307.265 ms. Even the pairs with the same majority show slower medians. These categories are observed during processing. A stall can itself affect the classification. They do not establish a causal OS scheduling decision.

The separate test outside XCTest also supplied pairs after both sides finished. In back, among 91 positions, the paired median rose 0.704 ms and the count at or above 16 ms rose from 9 to 15. In front, among 95 positions, the paired median fell 0.750 ms and the count fell from 1 to 0. These figures use the same absolute deadlines, while the earlier 600 ms comparison uses each arm's own finish. Keep both. The diagnostic archive includes the independent replay of the launch groups in `core-pairs.py`.

### Which part of the input became slower

A comparison of the first 600 ms after each operation can include different scheduled positions. I also checked the intersection of the two windows. It keeps a position only if both products have already finished and less than 600 ms has elapsed on both. The complete 30-key comparison, all common post-completion positions and the two separate windows remain in [round one](../evidence/2026-12-21-export-diagrams-and-input/comparison/completion.tsv) and [round two](../evidence/2026-12-21-export-diagrams-and-input/comparison2/completion.tsv).

| Short PDF, intersection | Matched positions | Main → candidate median (ms) | Main → candidate ≥16 ms | Slower pairs of launches | Summed change (ms) | Of which main-thread CPU after the handler (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| First integration | 201 | 8.952 → 10.815 | 21 → 38 | 26/32 | +326.359 | +235.960 |
| Second integration | 194 | 8.208 → 11.493 | 13 → 41 | 25/32 | +412.282 | +323.522 |
| Second, Return | 98 | 8.535 → 11.689 | 9 → 24 | 22/32 | +186.957 | +162.097 |
| Second, Backspace | 96 | 7.399 → 10.889 | 4 → 17 | 25/32 | +225.326 | +161.425 |

The last column subtracts handler CPU from the main-thread CPU observed through the display request. The other changes for all 194 matched positions were +5.975 ms waiting to start, +9.529 ms of handler CPU and +73.257 ms of wall time inside the measured interval without corresponding CPU time. Backspace bypasses the Return-specific cursor call in this harness. The slowdown appears in both actions. The publication interval had already ended at every position shown. These figures do not identify a particular scheduler policy or establish physical display latency.

### Full test run after the fixes

The complete candidate run with the 1 MiB, 160-diagram and large image options enabled exited 0. Six packages passed 2,001 cases. The hosted app, performance and UI targets passed 1,297, 44 and 31. That is 3,373 XCTest cases plus 305 frontend cases, with 32 skips, no failures and 419 runtime warnings. The two export-related environment warnings matched the earlier set. The 23 export and Print suites passed 163 cases and skipped three for a real print sheet or job. The 1 MiB case captured 51 of 51 planned pages at full scale in 5.38 seconds. The two exports and two Print preparations for 160 diagrams together took 10.773 seconds. Each operation checks every label. The 17- and 33-image test took 8.600 seconds, including both formats and confirmation that the transfer limit leaves no file.

I checked each test name in the 16 render lifecycle, 15 transport and 18 worker cases against the Swift declarations. All 49 appeared exactly once and passed. This run retains the failure and retries from earlier revisions separately.

### Universal build and desktop after the fixes

The [ad hoc DMG](../evidence/2026-12-21-export-diagrams-and-input/runtime/release3-shipping.json) is build 338, 13,669,496 bytes. The mounted application matched the build in 106 file and link entries. Both host and renderer passed strict local signature checks, and each arm64 and x86_64 executable matched its symbol UUIDs. Both report a minimum macOS version of 14. The host imports UTF8Span weakly. The renderer is 4,054,880 bytes. The Developer ID check rejected the ad hoc signature. This does not validate distribution signing, notarization, stapling or Gatekeeper on a distributed build.

The [universal sandbox test](../evidence/2026-12-21-export-diagrams-and-input/runtime/release3-universal/diagrams.json) finished all 12 HTML and PDF exports. The eight 160-diagram cases took 2.384–3.215 seconds, two at 320 took 5.230–7.165 seconds and two at 400 took 5.331–6.770 seconds, including launcher time. The last four had no optional timing. Their confirmed revision, content and page checks passed. The [translated renderer](../evidence/2026-12-21-export-diagrams-and-input/runtime/release3-universal/translated.json) also completed 160 in both formats in 3.144–3.253 seconds. This tests Rosetta on Apple silicon.

With an injected 2.5-second initial delay the native HTML and PDF controls returned 381,239 and 10,556 bytes in 3.688 and 3.112 seconds. The wrong version and the deliberate 16-second delay produced zero bytes. The translated controls gave the same byte counts and failure outcomes. A process wall time above 15 seconds for the deadline control includes startup and shutdown outside the render interval.

The [integrated renderer](../evidence/2026-12-21-export-diagrams-and-input/runtime/release3-images.json) and [universal renderer](../evidence/2026-12-21-export-diagrams-and-input/runtime/release3-shipping-images.json) each read every requested image once. The two small images were present in both formats. At 16 and 17 large images, each format kept four and reported 12 and 13 placeholders respectively. The 33rd distinct request stopped both formats after exactly 268,435,456 bytes transferred. No artifact was returned. The [mixed diagram test](../evidence/2026-12-21-export-diagrams-and-input/runtime/release3-integrated/mixed.json) passed in Markdown and MDX for both products.

For [desktop verification](../evidence/2026-12-21-export-diagrams-and-input/runtime/release3-desktop.json) I changed the outer identifier in a disposable copy and signed it ad hoc. I checked the host arm64 code section, entitlements, renderer and page bundle against the universal build. I used the actual File menu to open the fixture folder and the system panels to choose each destination. Durations include menu automation and checking for a new file. The dialog driver stopped twice on loss of focus before a Print command. Reopening the same running application restored focus without starting another process.

| Diagrams | HTML (seconds) | PDF (seconds) | SVG count | PDF pages | Boxes / arrows |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 160 | 3.111 | 3.094 | 160 | 2 | 480 / 320 |
| 320 | 4.928 | 5.290 | 320 | 3 | 960 / 640 |

I checked the ordered labels and page geometry, then inspected Poppler renders of both page breaks in the larger file. Rows 113 and 114, 233 and 234, and the final row 319 retained their labels and connectors. Separate Print commands in the same app process reached the 19-page paper preview in 3.732, 3.290 and 3.150 seconds for the 160 example. I cancelled each. No physical job was submitted.

The other four saves used a direct PNG, an internal symlink and an escaping symlink. The HTML bytes matched inside and outside the workspace. Both PDFs showed only the first two images and the third alternative text. Their metadata dates differ. Poppler PNGs at 144 dpi were identical. The separate pixel check found 28,672 red pixels, 28,672 green and zero blue in each. The outside destination was a file chosen through Save. I did not open its parent as a workspace.

### Rechecking the integrated renderer

The [ten exports on the integration](../evidence/2026-12-21-export-diagrams-and-input/runtime/release3-integrated/diagrams.json) used the same host and renderer executables as the third comparison. The six runs at 160 diagrams took 2.377–2.909 seconds, both runs at 320 took 4.298–4.739 seconds and both runs at 400 took 5.505–5.813 seconds. The four larger outputs carried the requested revision without a timing sample. The [mixed Markdown and MDX runs](../evidence/2026-12-21-export-diagrams-and-input/runtime/release3-integrated/mixed.json) preserved 128 distinct SVG IDs around an invalid diagram in both HTML files. Each corresponding PDF preserved the visible error and all 256 ordered labels. The four runs took 2.226–5.866 seconds.

The cross-check covered 24 artifacts in eight repeated cases across integration, universal and translated builds. Repeated HTML matched byte for byte. Each page in both repeated PDF exports and cross-product comparisons matched by rendered RGB. The comparison checks each build's own preview resources first, since changes from main affect the generated bundle. Translation on this Mac does not establish performance or compatibility on native Intel hardware.

### Simulator checks after the fixes

The release candidate's iOS 27 simulator results cover 57 unique cases with no failures or skips. I compared the test identifiers as well as the two result summaries. The app suite passed three grant, six smoke, two filename and two theme tests. The shared preview suite passed all 16 render lifecycle tests, four provider authority tests, six PDF piece captures, ten readiness tests and eight checks for leased resources, omission counts and network isolation. The simulator started in the shutdown state and was stopped at the end.

This was a correctness run. Load rose sharply during simulator startup. The short PDF runner and E9 declined admission during the spike. No desktop input measurement uses the simulator run as a control. This provides no physical input, energy or iOS device result.
