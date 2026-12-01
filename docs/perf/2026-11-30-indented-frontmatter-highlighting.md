# Editor latency after aligning indented frontmatter highlighting

Measured on November 30, 2026, using the isolated frontmatter change on
`c5864786`. The machine was an Apple M1 Pro with 16 GB of RAM, running
macOS 27.0 (26A428) and Xcode 27.0 (27A5194q) in Debug.

| Operation on a 1 MiB document | Samples (ms) | Budget (ms) | Result |
| --- | --- | ---: | --- |
| Hosted editor, ordinary insertion | 4.590 | < 16 | Pass |
| Hosted editor, paired insertion | 5.722 | < 16 | Pass |
| Hosted editor, marked-text updates and commit | 7.555 (maximum) | < 16 | Pass |
| Visible Markdown highlight after an edit | 17.028, 16.283, 16.234 | < 50 | Pass |
| Visible MDX highlight after an edit | 21.602, 22.936, 22.291 | < 50 | Pass |

`make test` produced these measurements in `PerformanceTests`. The hosted
editor uses `Fixtures/large-1mb.md` with an `AoldB` prefix and measures from
AppKit input through the scheduled SwiftUI update. The highlighting test uses
the same file for Markdown and prepends an import and a JSX element for MDX.
Each language gets one warm-up and three measured edits. The indented-fence
fixtures are covered separately by `MidDocumentThematicBreakTests`. These
timings check the existing large-document budgets.

In the EditorKit suite, WYSIWYG visible-range folding took 25.789 ms and
image-thumbnail folding peaked at 27.163 ms. Both stayed within 50 ms. In
earlier runs on a working tree that mixed this change with unrelated local
edits, these measurements varied and reached 54.450 ms and 77.191 ms
respectively. The measurements check the existing budgets and do not
establish a speedup.

A separate 1 MiB WYSIWYG Replace typing test peaked at 52.510 ms in the
EditorKit suite and 2.385 ms on its first isolated retry (16 ms budget).
On a second full EditorKit run, Replace typing peaked at 7.150 ms,
visible-range folding took 28.763 ms and image-thumbnail folding peaked
at 20.074 ms. The suite finished with zero failures and seven skips.

To repeat the two measurements from the repository root, run

```sh
make generate
xcodebuild -project Plainsong.xcodeproj -scheme Plainsong -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -onlyUsePackageVersionsFromResolvedFile \
  -parallel-testing-enabled NO \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget \
  -only-testing:PerformanceTests/PerformanceBudgetTests/testVisibleRangeHighlightUpdateAfterEditStaysUnderBudgetForLargeMarkdownAndMDX \
  test
```

### EOF and deep-indentation review fixes

On the second commit of this change (over `694f6210`), both new regressions
failed before the fix. Every SyntaxKit test passed with the fix, including a
viewport cut mid-line. On `large-1mb.md`, EditorKit's 30 native Replace typing
samples peaked at 3.447 ms (16 ms budget). Visible-range fold highlighting and
application took 28.630 ms. Image-thumbnail highlighting and application
peaked at 60.403 ms in the suite (50 ms budget) and 23.016 ms in the isolated
`WYSIWYGImageThumbnailI8PerformanceGateTests` retry.

`make test-hosted` passed on the same changes. Ordinary input took 5.329 ms,
paired input 6.217 ms, and marked-text updates and commit peaked at 6.262 ms.
The three visible-highlight samples after an edit peaked at 16.729 ms for
Markdown and 22.867 ms for MDX. The separate end-of-document Markdown samples
peaked at 34.691 ms in prose and 29.270 ms inside fenced code.

### CR-only frontmatter at EOF

`FrontmatterEOFScalingTests` times preparation of the parser input in Debug. The file
opens with `---`, repeats a 16-byte line ending in CR, and ends with `---` followed by
a space and a tab. Each timing is the fastest of three runs. Fixture construction,
tree-sitter parsing and drawing are outside the timed interval.

| Body lines | Before caching the next LF | After caching the next LF |
| ---: | ---: | ---: |
| 16,384 | 53.667 ms | 1.836 ms |
| 65,536 | 838.342 ms | 7.084 ms |

With four times as many lines, preparation took 15.6 times as long before the fix and
3.9 times as long after it. The scanner now remembers the next LF and CR independently,
so a missing LF requires one search per forward pass. Run the same benchmark with
`swift test --package-path Packages/SyntaxKit --filter FrontmatterEOFScalingTests`.

On the revision that added the CR-only fix, the hosted 1 MiB editor measured
7.508 ms for ordinary input, 6.168 ms for paired input, and a maximum of
7.687 ms for marked text. The first Markdown visible-highlight sample in the
full suite exceeded the 50 ms budget (341.562, 41.734, 17.973 ms). An isolated
rerun of that test recorded 16.995, 16.843 and 16.957 ms for Markdown and
22.497, 24.463 and 23.151 ms for MDX. No full hosted run repeated it, and CI
runs these budgets as information only (`TEST_RUNNER_CI=true`).

### Retained BOM and TOML keys

The third commit lets the scanner skip one leading U+FEFF before the opener and stops
YAML key tokens in `+++` blocks. Both add constant work per scan: one check of the first
three bytes (or the first UTF-16 unit) and one string comparison per metadata node.
`FrontmatterEOFScalingTests` now also times bridged UTF-16 storage. In Debug, with
the machine under load from a parallel build (load average about 20), the fastest of
three runs took 1.913 / 8.469 ms native and 1.854 / 8.386 ms bridged for 16K / 64K
lines, about 4.4 and 4.5 times. All 66 SyntaxKit tests passed.
