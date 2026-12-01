# Daily editing latency on macOS and iOS

These ten scenarios follow the original audit's priority order. It weighs how often an editor encounters each operation and how long it interrupts work. Frequency is an estimate. Measurements come from the same M1 Pro and local working tree based on `d9851d6c`, including the existing uncommitted changes. Native tests used Debug builds. The preview probe used the bundled JavaScript in fresh offscreen WebViews.

## Results

PR #321 was transferred onto `c5864786` and first published at `96e12524`. The timings below were collected on the implementation checkout identified above. The base and head of the published PR identify the code reviewers can inspect. They were not the two checkouts timed for this table.

Times are milliseconds unless marked otherwise. Each row gives the interval its probe actually observes.

| Rank | User action and measured interval | Before → after | What changed |
| ---: | --- | --- | --- |
| 1 | Edit a word or insert a paragraph in the middle of a 1 MiB split preview, bridge submission to matching `renderComplete` | Word **168.3 → 15.6**, paragraph **313.5 → 29.1** | Local DOM patches reuse unchanged paragraphs. Six samples per edit and build. Repeating on the final bundle gave 15.3 and 28.2. The editor's 150 ms debounce precedes this interval. |
| 2 | First render of a 1 MiB Markdown document in a fresh preview | **1,382 → 1,267** | An empty preview root receives the prepared Markdown fragment directly. Two observations per build, in baseline/updated/updated/baseline order. This baseline already includes the edit optimization in row 1. |
| 3 | Paste a TIFF-only image, time spent on the main thread obtaining the image | 1440p **40.26 → 0.22**, 4K **108.96 → 0.32** | Read TIFF metadata during paste and encode PNG during background placement. Five samples per size. The placement test also compares the resulting PNG with the reference image. |
| 4 | Finish a default smart-case workspace search over 2,000 files | **983 → 685** | Classify candidates in bounded batches, reuse root components and reduce repeated path and literal scans. Three service-completion samples. Results can appear before completion. |
| 5 | Write a modified local document through the durable-save path | 1 MiB **22.34 → 10.40**, 10 MiB **152.70 → 69.23**, 988 bytes **4.36 → 4.95** | Reuse the digest of the bytes being saved and verify the staged file against those bytes. The synchronized write, identity checks and recovery still run. Fourteen samples per size and build, reversing build order in the second set. |
| 6 | Finish an in-document find on 1 MiB, including the production 150 ms debounce | Zero matches **233 → 169**, one **235 → 182**, dense **363 → 303** | Scan contiguous ASCII using the existing literal-match prefix table. The dense query retained 10,000 matches and reported truncation on both builds. Three samples per query. |
| 7 | Refresh a file tree containing 800 articles and 4,000 dependency files | Default **243 → 226**, show all **1,593 → 1,382** | Reuse root normalization and scanner metadata keys. Five scans per mode after warm-up, with alternating mode order. The snapshots contained 818 and 4,836 entries on both builds. |
| 8 | Handle the first keystroke on 1 MiB after idle pauses from 0.1 to 4 seconds | Five of eight medians improved. At 1.2 s **19.40 → 16.16**. At 4 s **13.58 → 18.05**. | Bulk-copy ASCII from native text storage. Three first keys per pause. All eight results appear below. |
| 9 | Type while exporting 1 MiB of Markdown, event-to-update p95 | HTML **20.61 → 16.17**, PDF **19.48 → 17.68** | Move UTF-8 conversion and PDF page planning into the background span-decoding task. Skip redundant geometry reads for an unchanged frame. Main-thread stalls persist. |
| 10 | iOS Replace All synchronous command, two matches in a large draft | 1 MiB **71.27 → 14.07**, 4 MiB **259.31 → 45.50** | Reuse literal ASCII search, compare native storage in chunks and recheck edit authorization after a reentrant hook. Two recorded repetitions after warm-up on the same iPhone 17 Pro simulator. |

## Native file switching and iOS editing

Across all eight pauses in the first-key probe, median handler times (before → after, ms) were 13.25 → 10.77 at 100 ms, 17.06 → 13.06 at 300 ms, 4.12 → 6.17 at 500 ms, 13.09 → 14.55 at 700 ms, 17.93 → 14.38 at 900 ms, 19.40 → 16.16 at 1,200 ms, 18.06 → 11.04 at 2,000 ms, and 13.58 → 18.05 at 4,000 ms. Five improved and three slowed down in these three-sample groups.

The macOS sidebar baseline had one observation each for English (43.60 ms) and Traditional Chinese (54.06 ms). The final measurements were 106.71, 173.75, 40.80 and 68.28 ms for English and 41.90, 133.91, 55.03 and 57.31 ms for Chinese. These samples do not establish a faster sidebar switch. Each test checked the target, the first accepted edit and its saved contents. The cold preview result in row 2 uses a separate timer.

On the iOS simulator, the 4 MiB search phase for two matches fell from about 170 ms to 19.5 ms. At 10,000 matches, the complete synchronous command took 84.15 → 32.15 ms on 1 MiB and 269.08 → 72.57 ms on 4 MiB. Keyboard and display latency on physical devices remain unmeasured.

## Mixed-script copy after review

The original ASCII fast path at `96e12524` rescanned the prefix when a Unicode character appeared late in native text storage. The review fix keeps the copied bytes and converts the remaining UTF-16 range. Each cell below gives milliseconds for the base (`c5864786`), the initial PR (`96e12524`) and the review fix, in that order.

| Native storage fixture | Debug median (ms) | Release median (ms) |
| --- | --- | --- |
| 1 Mi ASCII characters | 1.362 / 0.936 / 0.947 | 1.410 / 0.493 / 0.459 |
| ASCII plus a trailing em dash | 1.693 / 2.625 / 0.941 | 1.804 / 2.210 / 0.469 |
| ASCII plus a trailing emoji | 1.317 / 1.956 / 0.617 | 1.359 / 1.538 / 0.134 |
| A Chinese character followed by ASCII | 1.315 / 1.344 / 1.300 | 1.366 / 1.389 / 1.285 |
| 1 Mi Chinese characters | 4.745 / 4.659 / 4.587 | 4.840 / 4.763 / 4.596 |

The probe times `nativeCopy` on `NSTextStorage.mutableString` and checks every output byte outside the timer. On the same M1 Pro, each build ran twice in forward then reverse order, with two warm-ups and eleven samples per fixture per run. Run `bash /path/to/Scripts/daily-latency-probes/run.sh native-copy updated Release` from each checkout and use `Debug` for the unoptimized build. [Recorded samples](../evidence/2026-12-01-native-copy-review.txt)

## Export and input

The opt-in `testTypingStaysIsolatedFromActiveHTMLAndPDFExport` alternates export and no-export typing arms and checks document-revision fences. The two-round Debug smoke test also records two complete warm exports per product without typing. Most of the PDF baseline was recorded under much higher system load than the final run. Wall-time and maximum-stall differences cannot isolate the effect of the patch.

| Metric on the 1 MiB fixture | HTML before → after | PDF before → after |
| --- | ---: | ---: |
| Mean warm export, seconds | 2.052 → 1.978 | 33.515 → 21.157 |
| Keystroke event-to-update during export, median ms | 7.41 → 6.93 | 9.51 → 7.72 |
| Longest main-thread busy slice during warm export, ms | 65.3 → 73.4 | 152.4 → 145.5 |
| Reported system load across typing arms | 16.89–19.43 → 18.48–21.16 | 21.41–274.15 → 10.20–10.87 |

Both products passed the document-change fence in both rounds. Both products reported `G1 FAIL` and `G2 FAIL` on both builds. Smoke mode records those results while allowing the XCTest to complete. The remaining stalls matter even though median user input improved. In a separate three-sample production HTML export probe the median was 2,172 → 1,867 ms.

## Interpretation and reproduction

- A cold preview still takes over a second on the 1 MiB fixture. The native document-open and sidebar-switch probes stop when the hosted editor shows the source. Their timers have different start and end points from the WebView probe.
- Saving 10 MiB still occupies the caller for about 69 ms. The paste optimization similarly moves expensive image conversion away from the main thread. It measures the time returned to the editor before link insertion.
- With all files visible, tree refresh still takes over a second. The scan includes filesystem work and has a long tail. The search result above includes filesystem reads and candidate planning but excludes query debounce.
- The initial split-preview comparison and raw samples are in `2026-12-01-split-preview-paragraph-edits.md`. `swift Scripts/measure-split-preview.swift` exercises the committed bundle. The second cold-render comparison used bundle SHA-256 `1da9dccd2a24cd2e6a063f50e428fa72085d237023cd55783ab219bc5f829f07` and `d80e1128c82661c97a9616a843d74742134e91e71559757cdbfb7f5ae78497b9`.
- The [recorded measurements](../evidence/2026-12-01-daily-interaction-samples.txt) include the paired timings, retained match counts, export gate results and simulator phase timings. For the save probe, pool `paired-old` with `reverse-old` for the baseline and the two `new` runs for the updated median. The preview prime rows measure first render. The paste rows measure main-thread image extraction. Load and filesystem caches can vary between runs.

The native comparisons use these test methods. Run one Xcode process at a time, with the macOS destination set to `platform=macOS,arch=arm64` and parallel testing disabled.

The pasteboard, durable-save and directory-scan probes are in `Scripts/daily-latency-probes`. From each source checkout on macOS, run `bash /path/to/Scripts/daily-latency-probes/run.sh save baseline` or `save updated` as appropriate. Substitute `paste` or `scan` for the other operations. The paste probe reproduces the original measured conversion steps on synthetic pasteboard data. The save and scan probes link the checkout's Debug WorkspaceKit objects. Each invocation uses a fresh temporary directory.

| Scenario | Scheme and test | Additional environment |
| --- | --- | --- |
| Sidebar and direct open | `Plainsong` · `PerformanceTests/AppBackedEditorPerformanceTests/testLargeFileOpenToHostedDisplayAndFirstEdit` | `-test-iterations 3` for the repeated series |
| TIFF-only paste | `Plainsong` · `PlainsongTests/AppStateTests/testTIFFOnlyPastePreservesPixelsAndPlacesPNG` | Default |
| Workspace search | `Plainsong` · `PerformanceTests/WorkspaceSearchPerformanceTests/testTwoThousandFileWorkspaceSearchUnderDefaultSmartCaseStaysWithinBudget` | Default |
| In-document find | `Plainsong` · `PerformanceTests/EditorFindPerformanceTests/testLargeFixtureFindQueryCompletionForZeroSparseAndDenseCases` | Default |
| First key after idle | `Plainsong` · `PerformanceTests/AppBackedEditorPerformanceTests/testFirstKeystrokeAfterAnIdlePause` | `TEST_RUNNER_PLAINSONG_RUN_IDLE_KEYSTROKE_PROBE=1` and `TEST_RUNNER_PLAINSONG_IDLE_KEYSTROKE_REPETITIONS=3` |
| HTML throughput | `Plainsong` · `PerformanceTests/ExportHTMLPerformanceTests/testProductionOffscreenExportTimeAndHostMemory` | `TEST_RUNNER_PLAINSONG_RUN_EXPORT_E9=1` |
| Export typing | `Plainsong` · `PerformanceTests/AppBackedEditorPerformanceTests/testTypingStaysIsolatedFromActiveHTMLAndPDFExport` | `TEST_RUNNER_PLAINSONG_RUN_EXPORT_E9_TYPING=1` and `TEST_RUNNER_PLAINSONG_EXPORT_E9_SMOKE=1` |
| Replace All | `PlainsongIOS` · `PlainsongIOSTests/IOSReplaceAllMainActorProbeTests` | `TEST_RUNNER_PROBE_REPS=2`, iPhone 17 Pro simulator, iOS 27 |

## Peak memory during a large text save

The text writer now creates its UTF-8 buffer when preparing the temporary file. It retains that buffer through publication and digest verification. The raw `Data` entry point still takes a snapshot because a caller can supply `Data(bytesNoCopy:)` backed by externally mutable storage. `testNoCopyInputKeepsStagedBytesAndDigestWhenBackingChanges` mutates that storage after staging and checks the published bytes and returned SHA-256.

On the same M1 Pro, each Debug process saved a fresh 64 MiB ASCII document to a missing file through `MarkdownFileStore.save`. Each process used the same probe and a different destination. `/usr/bin/time -l` measured the whole process, including construction of the source string. The elapsed column covers only the store call.

| Run | Writer | Peak memory footprint (bytes) | Maximum RSS (bytes) | Save (ms) |
| --- | --- | ---: | ---: | ---: |
| 1 | `4a163cd0` | 204702464 | 210518016 | 288.37 |
| 2 | Updated | 137413304 | 143196160 | 242.03 |
| 3 | Updated | 137528016 | 143294464 | 198.22 |
| 4 | `4a163cd0` | 204702440 | 210468864 | 247.24 |
| 5 | `4a163cd0` | 204620520 | 210419712 | 253.61 |
| 6 | Updated | 137380512 | 143196160 | 271.42 |

The median peak footprint fell by 64.17 MiB. Save times overlapped across the three runs per build, and other Xcode jobs were active on the machine. All six returned digests matched the independent on-disk SHA-256 `fae972222d455a2eaee1661ad9625502ec3bfc5ec38b87a6eec5afd5107331b5`.

To reproduce, run `bash /path/to/updated/Scripts/daily-latency-probes/run.sh save-memory updated` from each checkout on macOS. Use the updated probe for both versions so the checkout selects only the writer being measured.
