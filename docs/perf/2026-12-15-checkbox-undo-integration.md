# Native checkbox undo and ordinary typing

## Scope of the original comparison

The integration at `e40ee845` includes all of #389 (`f2585937`), #346
(`f4a0ca78`) and #392 (`3aa61588`). #392 subsequently landed on `main`
as `0ee9e8bb`. The integration also carries #389's completion and fence
changes, App removals, iOS input changes, preview bundle and acceptance
manifest. #346 changes scroll sync independently of task editing. With
typewriter sync enabled, typing and deleting follow the editor's visible
top line. A selection change no longer sends the caret line to the preview.
The [scroll decision](../decisions/2026-12-05-preview-follows-editor-viewport.md)
explains the change and the separate checkbox focus behavior.

The five series below had one-minute launch loads of 15.312–80.893 on
eight cores. Revisions, build paths and run order also changed between
series. Keep B's 19.806 ms miss and the Debug 45.791 ms observation in
the record. These runs cannot establish a regression-free typing path or
close the physical keystroke-to-screen gate.

The [writer review](2026-12-15-checkbox-writer-review.md) records a new
comparison with load checks before each launch and the post-activation
storage check in F. It also covers the isolated Debug replay.

## Revisions

The first December 15, 2026 comparison uses main `c8eda469`, the completion integration
`d3789457` (B) and `0aadc594` (F). B is the closer control. F combines the
native replacement from `f4a0ca78` with the shared task range lookup, checks
the document again after writer preflight and preserves the original state
character on undo. Comparing F with main also includes B's editor changes.

## What the tests cover

`PreviewCheckboxEditorTests` uses a mounted editor. The mixed list and quote
case toggles a tab, undoes to the original bytes and redoes the edit while
preserving an adjacent task. The suite also covers document replacement,
revision changes, a newly fenced session, composition and redundant clicks.
`EditorCommandProxyReplacementTests` checks the replacement boundary itself.
The Mac host passed 23 cases including the native writer, line targeting,
two AppState cases and real WKWebView clicks. The four EditorKit suites
selected below passed 51 cases. The preview suite passed 303.

```sh
swift test --package-path Packages/EditorKit --filter 'EditorCommandProxyReplacementTests|EditorReplaceWriteOutcomeTests|EditingBehaviorsSupportTests|EditorVisibleTopTests'
export XCODE_TEST_TARGETS='PlainsongTests/PreviewCheckboxEditorTests PlainsongTests/PreviewCheckboxWritebackLineTests PlainsongTests/PreviewIntegrationTests PlainsongTests/AppStateTests/testPreviewCheckboxWritebackUpdatesOnlyRequestedTaskLine PlainsongTests/AppStateTests/testPreviewCheckboxWritebackIgnoresStaleRenderVersion'
make test-hosted
```

The first `make -k test SHARED_PACKAGE_BUILD=1 TEST_PACKAGES_JOBS=1`
on `79bede2b` had one Debug budget failure in `EditorReplaceWYSIWYGPerformanceTests`.
The thirteenth of 30 insertions with an applied Replace snapshot took 45.791 ms
against a 16 ms limit. The same test product passed in isolation, with a
maximum of 3.302 ms. [Both series](../evidence/2026-12-15-checkbox-undo-integration/wysiwyg.tsv)
are retained. The remaining four packages, tooling and sandbox probes passed
when run separately after the EditorKit lane stopped. The cause of the first
miss is unresolved.

```sh
python3 Scripts/ci/package-workspace.py test EditorKit \
  EditorReplaceWYSIWYGPerformanceTests/testLargeFixtureWYSIWYGTypingWithAppliedReplaceSnapshotStaysUnderBudget
```

After incorporating B's pending completion refresh (`f2585937`), the same
aggregate on `70066857` passed in one run. The six package suites reported
2,068 cases including 11 skips. All 23 selected Mac host tests and 303
preview tests passed, along with the tooling and sandbox checks. The slowest
of the [30 WYSIWYG insertions](../evidence/2026-12-15-checkbox-undo-integration/wysiwyg-final.tsv)
took 2.112 ms. This repeat does not establish why the first run exceeded 16 ms.

## Release procedure

The [container report](2026-12-15-checkbox-containers.md) gives the exact build
and launch commands for the shared run. All builds used macOS 27.0 (26A428),
Xcode 27.0 (27A5194q), an eight-core M1 Pro with 16 GiB and `Fixtures/large-1mb.md`.
The `PerformanceTests` source tree was `8bae363f6010adca29cf9b4525aafe9ccc4912f6`.
The hot-path test records the slowest of 200 plain Markdown, 200 Markdown newline,
50 Markdown pair, 200 plain MDX and 50 JSX trigger decisions for each launch.
The public editor test records one ordinary insertion, one automatic pair and the
slowest of four marked-text updates per launch. The [budget](../release-performance.md)
is below 16 ms. These checks exercise ordinary typing with the replacement
bridge installed. They do not time a click, actual keyboard input or display scanout.

## Initial comparison

All 12 relevant launches passed both tests. The [records](../evidence/2026-12-15-checkbox-undo-integration/launches.tsv)
show the original process numbers from the five-build order `main E B F H`,
its reverse twice, then the original order. E and H were the container and
completion boundary comparisons. Load at launch ranged from 15.31 to 21.96.

| Metric in ms | Main median | B median | F median | Main max | B max | F max |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Ordinary insertion | 5.808 | 3.626 | 6.072 | 5.867 | 5.007 | 6.360 |
| Automatic pair | 5.719 | 5.358 | 4.323 | 6.137 | 7.511 | 5.291 |
| Slowest marked-text update | 6.217 | 5.611 | 6.090 | 8.142 | 6.343 | 6.482 |

The hottest decision took 0.821 ms on main, 0.212 ms on B and 0.509 ms on F.
B and F had [identical test executables](../evidence/2026-12-15-checkbox-undo-integration/binaries.tsv).
The main test executable had a different file digest. The arm64 `__TEXT,__text`
dump from `xcrun otool -arch arm64 -X -s __TEXT __text` had the same SHA-256
on all five builds, `b057fa2eb7ec0e66afe40b0576b804e98815baf1c3239191fabc02ebbff14d49`.
The ordinary insertion median increased 2.446 ms against B and 0.264 ms against
main. The second comparison reused the same products with a different order.

## Balanced repeat

The [repeat](../evidence/2026-12-15-checkbox-undo-integration/repeat.tsv)
ran `main B H F`, `B F main H`, `F H B main`, `H main F B`, then the same
four blocks in reverse block order. Every arm occupied every position twice.
The relevant 24 launches all passed. The largest hosted value was 10.436 ms
on main, 5.400 ms on B and 8.577 ms on F. One-minute load ranged from
29.73 to 77.17 for the three builds.

| Hosted median in ms | Main | B | F |
| --- | ---: | ---: | ---: |
| Ordinary insertion | 5.252 | 4.215 | 5.215 |
| Automatic pair | 4.874 | 4.021 | 3.371 |
| Slowest marked-text update | 5.704 | 4.779 | 5.608 |

Within the eight four-process blocks, F was slower than B on ordinary insertion
in eight and on the slowest marked-text update in seven. The medians of those
paired differences were +0.843 and +0.895 ms. Against main, the corresponding
counts were two and four, with paired medians of −0.224 and −0.166 ms.

## Fixed host path

The [third series](../evidence/2026-12-15-checkbox-undo-integration/same-path.tsv)
cloned each saved Release product and test plan into the same temporary location
before each launch and checked both binaries against the original hashes.
The block order was `H F B main`, `B H main F`, `main B F H`, `F main H B`,
`B main H F`, `H B F main`, `main F B H`, `F H main B`. Each process had
one of four positions twice per build. The relevant 24 launches all passed.

| Hosted median in ms | Main | B | F |
| --- | ---: | ---: | ---: |
| Ordinary insertion | 4.911 | 4.829 | 4.876 |
| Automatic pair | 4.559 | 3.289 | 3.312 |
| Slowest marked-text update | 5.623 | 5.658 | 5.433 |

The largest F value was 6.251 ms. F was slower than B for ordinary insertion
in four of eight blocks, with a paired median of −0.024 ms. The gap seen in
the earlier runs was inconsistent. The order and load also changed, so the
third run cannot isolate the effect of the path. Relevant launch load was
39.59–66.09.

## Refreshed completion baseline

The [new builds](../evidence/2026-12-15-checkbox-undo-integration/final-binaries.tsv)
used main `c8eda469`, B `f2585937`, F `70066857` and H `baebc37b`. The build
command added `ONLY_ACTIVE_ARCH=YES ARCHS=arm64`. All four used the same
performance test sources. B, F and H shared the same test executable. The
arm64 instruction dump matched across all four, with SHA-256
`cdbba623dca97ac531c432d43e047c72cfe21eb21e842c108a926852f1bc32de`.
The run repeated the fixed path order, checking the app, test binary and
test plan against their saved hashes before each process.

| Hosted metric in ms | Main median | B median | F median | Main max | B max | F max |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Ordinary insertion | 6.321 | 5.864 | 5.267 | 7.371 | 6.641 | 6.553 |
| Automatic pair | 5.162 | 3.849 | 5.620 | 7.312 | 7.362 | 6.459 |
| Slowest marked-text update | 6.245 | 6.501 | 5.456 | 9.265 | 19.806 | 6.567 |

In the [launch records](../evidence/2026-12-15-checkbox-undo-integration/final.tsv),
all eight F and eight main launches passed both tests. B exceeded the budget
on marked text in launch 16 at a one-minute load of 80.89. That row is
included. Relevant load ranged from 20.73 to 80.89. F's largest hot-path
decision took 0.272 ms. The paired insertion median was 0.420 ms faster
than B. Automatic pairing took longer in five of eight blocks, with paired
medians of +0.848 ms against B and +0.452 ms against main.

The [repeat with the same binaries](../evidence/2026-12-15-checkbox-undo-integration/final-repeat.tsv)
used the same order and one shared launch path in a fresh directory. All
32 processes passed both tests, including the eight B launches. Relevant
one-minute load ranged from 42.28 to 60.48. F's largest hosted update was
6.498 ms and the slowest hot-path decision was 0.254 ms.

| Hosted median in ms | Main | B | F |
| --- | ---: | ---: | ---: |
| Ordinary insertion | 5.075 | 5.310 | 5.120 |
| Automatic pair | 5.117 | 3.492 | 3.100 |
| Slowest marked-text update | 5.438 | 5.554 | 5.170 |

The paired ordinary insertion median was +0.090 ms against main and
−0.206 ms against B. Pair insertion was slower in two blocks against main
and three against B, with paired medians of −1.914 and −0.258 ms. The
earlier pairing penalty changed direction. Both runs were under load, so
they support the per-event budget on F without establishing a speedup.
