# WYSIWYG Stable-Promotion Audit — updated 2026-12-12

## December candidate — owner sign-off still open

Merged main `7df339a` into the promotion branch, retaining both preview line breaks
(#347) and the stored WYSIWYG opt-out. The following checks supplement the earlier
matrix; none substitutes for the [owner checklist](wysiwyg-dogfood-checklist.md).

| Change | Regression coverage | Owner check |
|---|---|---|
| Gutter clipping (#273) | `EditorLineNumberGutterViewTests.testGutterNeverPaintsOutsideItsColumn`, `WYSIWYGLineNumberGutterPointerGateTests` | Scroll and click with line numbers |
| Attachment descender and paragraph style (#274) | `WYSIWYGImagePaintedGeometryTests` checks ready and missing images | Accept the inline baseline about 18% above the bottom |
| Appearance menu and glass themes (#336/#337) | `AppAppearanceTests`, `GlassThemeHostedTests`; Editor uses content height above a 468 pt minimum | Check contrast in both appearances, Settings footer and toggle |
| Out-of-bounds AX selection and string requests (#354/#355) | `EditorAccessibilitySelectionTests`, `EditorAccessibilityStringTests` | VoiceOver across folds and images |
| No minimum workspace size (#362) | Hosted small-window tests cover source + preview (split shell requires macOS 27) | Resize WYSIWYG below 300 pt and back |

**Marked text:** switching layouts also reconfigures thumbnails. The earlier fold-only
test missed the full-storage attribute removal during teardown and context creation.
`WYSIWYGLayoutSwitchMarkedTextTests` now reproduces the premature removal on the old
code and checks commit in source and cancellation after returning to WYSIWYG. Projection
stops immediately; stale attributes are removed only after unmarking, before a fresh plan.
The tests call the editor's methods directly. In the app a switch made during a composition
already waits until it ends, so this is a second guard.

**B1/I5/L5:** on macOS 26.6.2 with Traditional Zhuyin enabled, the first actual-event
run failed at the heading boundary (unexpected committed text). The complete rerun
passed 7/7, no skips, 20 scenarios in 63.3 s (`9754210`, STTextView 2.4.1). This was
the opt-in CGEvent harness, not physical typing. Confirm the heading on a fresh launch.

**B10/L8/I8:** [December measurements](perf/2026-12-12-wysiwyg-promotion.md) pass the
one-paragraph gates. The [presented-range gate](perf/2026-12-01-wysiwyg-viewport-gate-presented-range.md)
exceeded 50 ms once for a single file (59.950 ms); all three viewport-only reruns passed.

## Original audit

Re-verification of every gate in `docs/wysiwyg-release-checklist.md` (A, B1-B13, C, D),
`docs/image-thumbnail-gates.md` (I0-I10) and `docs/link-folding-gates.md` (L1-L9) against
`origin/main` `1428bf1`, before the D.4 promotion, and the pointer path again after merging
`origin/main` `03db181` (with #214) on 2026-10-26, and the EditorKit suite and perf gates
again after merging `origin/main` `d9dc9221` on 2026-11-13. Most evidence dates from
June-July; the editor changed a lot since. This audit asks, per gate: does the cited
evidence still run, does it still pass, and could a later change have invalidated it?

**October–November result:** the cited automated functional gates that were rerun passed, and B10, L8 and I8 pass alone and in the
full suite. The click-layout fix landed in #214 and its pointer gates pass on the merged
branch. One blocker remains: the owner's dogfood sign-off
(`docs/wysiwyg-dogfood-checklist.md`), which includes the owner-run actual-IME harness. No WYSIWYG product bug was found. Four test
gaps were closed with new tests and one perf record.

**Found and fixed on 2026-11-13:** the production-viewport perf gate this audit added
passed alone (27.7-29.6 ms) but failed in every local full-suite run, on the pre-merge
build too, with a first counted sample of 107-143 ms. The earlier "contention" reading was
wrong. Five WYSIWYG test fixtures left 75 windows on screen, and a Core Animation commit
for them fell inside that sample. The fixtures now hide their windows after each test and
the gate passes in the full suite. It was a test-suite artifact (finding 7).

## What changed since the evidence

| Change | Could affect | Checked by |
|---|---|---|
| STTextView 2.3.10 → 2.4.1 (#180): viewport extends up to half a screen above the visible area; layout sizing reworked; default paragraph style now stamped on existing text | Pointer hit-testing, geometry (B13), visible-range cost (B10/L8/I8), IME | All pointer/geometry gates rerun; new production-viewport perf gate; `STTextView+NSTextInputClient.swift` is unchanged between the two tags (the diff is layout, sizing, gutter, completion, mark commands, paragraph style) |
| Typing path (#180): `isInstalled` no longer treats `nil === nil` as installed | Source-only invariant A.3, WYSIWYG enable/disable | `WYSIWYGNativeInteractionGateTests.testDisablingFoldingThatWasNeverEnabledDoesNotTreatNilAsInstalled` and the delegate-forwarding tests pass |
| Visible-top scroll sync (#185, squashed into #180) | Source+preview only | Not WYSIWYG-reachable; covered by the preview/scroll suites in CI |
| EditorKit-owned line-number gutter (#189) | Pointer x-offset in the WYSIWYG hit-test, which subtracts STTextView's own `gutterView` | New `WYSIWYGLineNumberGutterPointerGateTests` |
| Element-cache trimming with revalidation (#180, #197 squashed into #189) | Attribute-only edits make TextKit drop paragraphs the zero-width projection built | New `WYSIWYGElementCacheTrimGateTests` |
| Whole-source assignment resets (#154) | Image markers and folds after App text replacement | Hosted `testHostedSameLength*RestoresImageThumbnailAndFoldsWithoutAnEdit` (3) pass |
| Replace/Find (#145/#151) | WYSIWYG Replace authority, presentation recovery | `EditorReplaceWYSIWYGTests` (17), batch WYSIWYG recovery (2) and 13 hosted Replace/Keep Mine WYSIWYG tests pass |
| iOS integration (#188): fold model and parser moved to `SyntaxKit`; EditorKit keeps typealiases | Every fold/reveal gate | EditorKit gate tests now exercise the SyntaxKit code through those aliases; `WYSIWYGFoldModelTests` (14) pass |
| Line-end fold hanging space (#251): the projection turns a projected U+200B that ends a line into a near-zero-width hanging space | Geometry (B13), pointer, every fold recompute (B10/L8/I8) | #251's `WYSIWYGLineEndFoldGeometryTests`, the full EditorKit suite and the 2026-11-13 perf rerun, which shows no cost in a paired before/after |
| Table model (#250, table gate T1): the fold parser can return table regions | Fold parse cost and range | Off by default (`tableRegionsEnabled: false`) and reachable only through an internal test hook; tables stay raw in every mode (`docs/table-wysiwyg-gates.md`). Full EditorKit suite passes |

## How it was run

- `cd Packages/EditorKit && swift test` (full suite): 516 tests, 8 opt-in skips, 1 failure
  (L8 at load 85-106; see B10/L8 below). Every other WYSIWYG class passed.
- `swift test --filter` for the cited MarkdownCore (`MarkdownImageRegionsTests`, 5) and
  WorkspaceKit (`WorkspaceImageThumbnailProviderTests`, 9 cited) tests: all pass.
  `cd Packages/SyntaxKit && swift test` (the fold model's new home): 12 tests pass.
- Hosted, PlainsongTests only (never PlainsongUITests), screen locked, on `04e37fa`
  (main + test-only commits): `AppStateTests` 175 passed, 1 skip (case-sensitive volume);
  19 WYSIWYG methods of `EditorFindHostedGateTests` 16 passed, 3 opt-in skips (two
  typing probes, one stress run).
- Hosted again with the promotion changes: `AppStateTests`, `WYSIWYGPromotionAppStateTests`,
  `MenuBarStateTests` and the same 19 methods: 200 executed, 196 passed, 4 opt-in skips,
  0 failures.
- Perf reruns: `docs/perf/2026-10-24-wysiwyg-promotion-gates.md`.
- Final full EditorKit suite on the promotion head `a56f412`: 520 tests, 8 opt-in skips; the
  three new gate classes pass except the production-viewport perf gate, which failed at
  80.256 ms at load 84-89 (it passed 3/3 at load 12-14; see the perf record).
- **After merging `origin/main` `03db181` (2026-10-26, #214 and #216/#220/#196):** full
  EditorKit `swift test`, 528 tests, 9 opt-in skips. Every pointer-path test passes:
  `WYSIWYGNativePointerGateTests` 5, `WYSIWYGEdgeSnappingGateTests` 17,
  `WYSIWYGLinkNativePointerGateTests` 2, `WYSIWYGImageThumbnailNativePointerGateTests` 4,
  #214's `WYSIWYGPointerHitTestTests` 6 and `WYSIWYGWrappedLinePointerTests` 1, and this
  audit's gutter-pointer and cache-trim gates. The one failure was the production-viewport
  perf gate at 126.578 ms (samples `[126.578, 75.844, 39.553]`) while load rose from 14 to 47;
  B10, L8 and I8 stayed normal in that run (25.957, 19.256, 17.682 ms). Run alone four times
  at load 43-48 it passed every time at 28.8-30.3 ms. It has now failed twice inside the full
  suite and never alone, so it is flaky in full-suite context, not a regression.
  (Superseded by the next bullet: it fails every time in the full suite.)
- **After merging `origin/main` `d9dc9221` (2026-11-13, 16 commits including #251 and
  #250):** full EditorKit `swift test` on `78da1a41`, 560 tests, 9 opt-in skips, 1 failure,
  run four times at load 3.2-6.8. The failure is the production-viewport perf gate each
  time, first counted sample 108.8-127.4 ms, the next two 27.8-33.8 ms; B10, L8 and I8 are
  normal in the same runs. The pre-merge head `0ea968cf` (552 tests) fails the same way in
  3 of 3 runs (106.6-143.2 ms), so the merge is not the cause. `--filter WYSIWYG` alone
  reproduces it; the non-WYSIWYG classes plus the gate do not, and no single WYSIWYG class
  paired with the gate does. Alone the four perf gates pass 3 of 3. Record:
  `docs/perf/2026-11-13-wysiwyg-promotion-gates-after-main-merge.md`. CI ran the hosted
  shards, PreviewKit and preview-src on this merge and passed; the hosted WYSIWYG tests
  were not rerun locally.
- **After hiding the fixtures' leftover windows (2026-11-13, finding 7):** full EditorKit
  `swift test`, 560 tests, 9 opt-in skips, 0 failures in 4 of 4 runs at load 5.1-8.2. The
  production-viewport gate's samples are 27.6-32.7 ms, B10 23.8-25.7 ms, L8 16.7-17.0 ms
  and I8 17.0-22.5 ms. Record:
  `docs/perf/2026-11-13-wysiwyg-viewport-gate-leftover-windows.md`.
- Not run locally: full `make test` (it includes PlainsongUITests, which kill a running
  Plainsong), PreviewKit and preview-src (no WYSIWYG code path), and the opt-in
  actual-IME harness (owner-run; it switches the system input source). CI runs the first
  two on this PR.

## A. Mechanism

| Gate | Evidence rerun | Invalidated by a later change? | Status |
|---|---|---|---|
| A.3 Source canonicality | `testProductionFoldPresentationCopyUsesRawBackingString`, `testAccessibilityValueRemainsRawMarkdownSource`, `testPasteIntoFoldedAndRevealedRegionsMutatesBackingSourceOnly` pass | Cache trimming edits attributes below the viewport: new trim gate proves text and fold attributes stay identical | Holds |
| A.3 Geometry sanity | B13 passes | STTextView 2.4 layout sizing: B13 still passes | Holds |
| A.3 Source-only unchanged | Evidence was `make test` (2026-06-26). Rerun: full EditorKit, AppStateTests, hosted source-mode Replace/Keep Mine tests | #180 fixed a source-mode path that invalidated the whole layout on every keystroke (performance, not text) | Holds; full suite is CI's |
| A.3 Source+preview unchanged | Not WYSIWYG-reachable | #185 is source+preview only | CI |
| A.3 Attribute compatibility | `testDevelopmentInlineFoldRevealFoldsIncludedConstructsAndDefersLinks`, `testPartialHighlightApplyPreservesTextAndSelection` pass | Highlight apply now skips equal runs (still the same stored result) | Holds |
| A.3 No undo pollution | `testAttributeOnlyPresentationDoesNotEnterUndoOrRedoStack`, `testWYSIWYGUndoRecomputesFoldRevealStateWithoutUndoingPresentation` pass; trim gate checks Undo | — | Holds |
| A.4 Mechanism decision | Content-storage projection unchanged; STTextView 2.4.1 still owns the layout-manager delegate | Doc comments still called it a "non-user-facing development hook": fixed in three files | Holds |

## B. Gate-rerun matrix

| # | Evidence rerun | Invalidated by a later change? | Status |
|---|---|---|---|
| B1 Zhuyin | Opt-in, skipped by default. Deterministic marked-text coverage passes: `WYSIWYGIMESpikeTests` (4), `testTrimIsRefusedDuringMarkedTextComposition`, the gutter keeps its width during marked text | STTextView 2.4.1 did not change `NSTextInputClient`, but the last owner IME run (2026-07-12) predates it, #180's typing changes and #189 | **Owner rerun required** (R9) |
| B2 Pinyin | Same | Same | Dropped: Pinyin is not tested since 2026-11-17 (`docs/decisions/2026-11-17-zhuyin-only-ime-testing.md`) |
| B3 Arrow near folds | Both cited tests pass | — | Holds |
| B4 Reverse shift-selection | Both cited tests pass | — | Holds |
| B5 Pointer click | Three cited tests pass; new gutter-visible test passes | Every pointer click laid out the whole document; #214 hit-tests the viewport | Holds; reran green after #214 |
| B6 Pointer drag | Passes | Same hit-test, replaced by #214 | Holds; reran green after #214 |
| B7 Raw copy | Both cited tests pass | — | Holds |
| B8 Paste | Passes | — | Holds |
| B9 AX value | Passes | — | Holds |
| B10 Visible-range perf | 20.7–26.5 ms on 2026-12-12 (see viewport exception above); 24.8-27.6 ms over 3 isolated runs (was 26.964 ms); 27.4-33.3 ms on 2026-11-13, with the pre-merge build at 26.5-32.0 ms in the same session | The gate times one line; production requests the whole padded viewport, which STTextView 2.4 made taller. New production-viewport gate: 27.2-30.0 ms over a 6,324-unit request alone (27.7-29.6 ms on 2026-11-13). Its first sample was 107-143 ms in every full-suite run until the fixtures' leftover windows were hidden; 27.6-32.7 ms in 4 full-suite runs since. On 2026-12-01 the gate took its range from the presented layout instead of the raw one (finding 2): 6,232 units for a single file and 4,156 for a folder workspace, 29.7-38.5 and 25.4-31.6 ms alone at load 14-16 (`docs/perf/2026-12-01-wysiwyg-viewport-gate-presented-range.md`) | Holds (findings 2 and 7) |
| B11 Undo/redo | Both cited tests pass | — | Holds |
| B12 Source regression | See "How it was run" | `make test` now includes PlainsongUITests, which this audit must not run | Holds locally; full suite is CI's |
| B13 Geometry | Passes | — | Holds |

## C. UX policy

| Gate | Evidence rerun | Status |
|---|---|---|
| C.1 Reveal timing | B10 and the production-viewport gate under budget; selection-driven reparse covered by the hosted Replace/Keep Mine tests | Holds; dogfood §2 rechecks the feel |
| C.2 Edge snapping | `WYSIWYGEdgeSnappingGateTests`: all 17 pass, including the 10 cited | Holds; pointer rows reran green after #214 |
| C.3 Selection on delimiters | Cited tests pass; `EditorInteractionRegressionTests` 9/9 | Holds |
| C.4 Copy policy | Cited tests pass | Holds |
| C.5 Link folding | L1-L9 below; the owner IME run is from 2026-07-06 | Holds; owner IME rerun required |

## D. Mode integration

| Gate | Evidence rerun | Status |
|---|---|---|
| D.1 `⌘⇧P` cycle | Enabled/disabled cycle and mechanism-failure tests pass on main. The 2026-06-27 manual label check used labels this PR changes | Holds; dogfood §9 rechecks labels |
| D.2 Persisted enum + migration | Both migration tests and the persistence test pass. The persistence test toggled source only → source + preview, which assumed the off default; it now walks source only → WYSIWYG → source + preview | Holds |
| D.3 Kill switch + recovery | New coverage for live Settings fan-out, direct refusal, banner and retry. The Settings switch stays as the kill switch, now on by default; an opt-out stored before the promotion is kept (`WYSIWYGPromotionAppStateTests`) | Holds |
| D.4 Labeling | First two boxes are true of main. The third is this PR, pending sign-off | Open |

## E. Construct scope

Unchanged: this PR adds no construct. Reference links, autolinks, ineligible and
single-file images, fenced code, tables, Mermaid/math and MDX stay raw (`testL1ReferenceLinksAutolinksAndImagesStayRaw`,
`testI1ReferenceAutolinkEmptySourceAndMalformedFormsDoNotEmitImageRegions`,
`testSingleFileModeProvablyKeepsImageThumbnailsRawAtAppBoundary` pass).

## Image thumbnails I0-I10

| Gate | Evidence rerun | Status |
|---|---|---|
| I0 Mechanism | `WYSIWYGImageThumbnailPresentationTests` (21, incl. the #80 raw-copy/AX/undo invariants) pass | Holds |
| I1 Model | 5 MarkdownCore + 3 EditorKit cited tests pass | Holds |
| I2 Render policy | 4 WorkspaceKit loader tests, the presentation/render-policy tests and hosted `testWorkspaceReloadInvalidatesOnlyChangedAllowlistedRasterPaths` pass; #154 same-length reload tests pass | Holds |
| I3 Caret/selection | 7 cited tests pass | Holds |
| I4 Copy/paste | 2 cited tests pass | Holds |
| I5 IME | Opt-in; last owner run 2026-07-12 | **Owner rerun required** |
| I6 Pointer | 4 cited tests pass | Holds; reran green after #214 |
| I7 AX | 3 cited tests pass | Holds |
| I8 Perf/memory | 16.2–21.1 ms on 2026-12-12; 16.2-17.3 ms over 3 runs (was 15.234 ms), 16.5-16.8 ms on 2026-11-13; in-flight typing, off-main decode, 32 MiB cache tests pass | Holds |
| I9 Undo/redo | 3 cited tests pass | Holds |
| I10 Security | 5 WorkspaceKit cited tests pass | Holds |

## Link folding L1-L9

| Gate | Evidence rerun | Status |
|---|---|---|
| L1 Model | 3 cited tests pass | Holds |
| L2 Styling/pointer policy | Passes; the Decision Log policy is unchanged | Holds |
| L3 Destination-edge snapping | 3 cited tests pass | Holds |
| L4 Copy/paste | 2 cited tests pass | Holds |
| L5 IME | Opt-in; last owner run 2026-07-06 | **Owner rerun required** |
| L6 Pointer | 2 cited tests pass | Holds; reran green after #214 |
| L7 AX | Passes | Holds |
| L8 Perf | 14.6–18.3 ms on 2026-12-12; failed once at 159.651 ms in the full suite at load 85-106 (the other samples were 24 and 30 ms); 15.6-16.0 ms over 3 isolated runs at load 12-14 (was 16.968 ms); 16.1-16.3 ms alone and 16.9-17.0 ms in 7 full-suite runs on 2026-11-13 | Holds (contention, R15) |
| L9 Undo/redo | Passes | Holds |

## Findings and what this PR did

1. **Cache trimming was untested under WYSIWYG.** Added
   `WYSIWYGElementCacheTrimGateTests`: a trim keeps text, fold attributes, selection,
   scroll and Undo, and a trimmed paragraph is rebuilt by the projection with its `**`
   and hidden link destination still zero width (a control proves an untrimmed paragraph
   is not rebuilt).
2. **The perf gates time a paragraph, not a viewport.** Added
   `WYSIWYGViewportPerformanceGateTests`, which times highlight and attribute apply over
   the range `MarkdownEditorView` requests for a laid-out 1200 x 800 editor. The timed
   editor is a separate scroll view outside the window, so the in-window fold layout of
   that viewport is not in the number. Until 2026-12-01 that range came from the raw
   layout: the windowed editor had no highlight, folds, image presentation or app chrome.
   The 2026-12-01 review of `44e3c41c` pointed out that folded links and image placeholders
   move the production viewport, so the windowed editor now gets the app's chrome and the
   presentation over each requested range until the viewport lies inside a presented range,
   for a single file and for a folder workspace. The raw range had overstated the request
   (6,324 against 6,232 and 4,156 units); the gate still passes
   (`docs/perf/2026-12-01-wysiwyg-viewport-gate-presented-range.md`).
3. **The pointer gates run with line numbers off.** Added
   `WYSIWYGLineNumberGutterPointerGateTests`; offsetting the click by the gutter width
   makes it fail.
4. **Former blocker: a WYSIWYG click laid out the whole document.** The hit-test called
   `ensureLayout(for: documentRange)` and enumerated every fragment. #214 hit-tests the
   viewport instead (a bounded TextKit band around the point when the viewport is stale,
   native `mouseDown` when that band cannot place the caret). B5, B6, C.2 pointer, I6, L6
   and the gutter test reran green on the merged branch.
5. **Doc drift fixed:** EditorKit doc comments in `WYSIWYGInlineFoldPresentation.swift`,
   `EditorReplaceTypes.swift` and `WYSIWYGZeroWidthTextContentProjection.swift`; the
   checklist's §D intro still described the pre-June binary toggle. Two comments in
   `MarkdownSTTextView.swift` and `MarkdownSTTextView+WYSIWYGCaret.swift` still say
   "non-user-facing development hook"; fixed after #214 merged.
6. **Left as follow-ups:** Swift names still say Experimental
   (`experimentalWYSIWYGEnabled`, `isExperimentalWYSIWYGAvailable`, the `...ExperimentalFlag...`
   test names) and the EditorKit API still says development
   (`MarkdownEditorDevelopmentPresentation`, `_developmentPresentation`,
   `_developmentImageThumbnails`). The UserDefaults key keeps its name on purpose (D.3).
7. **Fixed: the production-viewport perf gate failed in the full EditorKit suite.** Found
   on 2026-11-13. `WYSIWYGViewportPerformanceGateTests` passed alone at about 28 ms and
   failed 7 of 7 full-suite runs at load 3-7 (4 on the merged head, 3 on the pre-merge
   head): its first counted sample, taken after the test's own warm-up call, was
   107-143 ms. Five WYSIWYG fixture factories showed a window per test and never hid it,
   so 75 windows were on screen when the gate ran. A Core Animation run-loop timer commits
   a transaction for the on-screen windows on the main thread (about 4 ms with 1 window,
   about 77 ms with 76), and it fired inside the gate's first sample, during the probe's
   `await`. `TestWindowTeardown` now hides each fixture window when its test finishes; the
   gate then passes 4 of 4 full-suite runs at 27.6-32.7 ms. The cost depends on the number
   of on-screen windows in the process, not on session length, so this was a test-suite
   artifact and not an editor regression. Not established: what arms the timer, and one
   151.584 ms I8 sample in 21 `--filter WYSIWYG` runs after the change (none in 5
   full-suite runs). CI could not show the failure, because perf budgets only print there
   (R15). Record: `docs/perf/2026-11-13-wysiwyg-viewport-gate-leftover-windows.md`.
