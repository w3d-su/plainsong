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
earlier runs on a mixed working tree based on `d9851d6c`, these measurements
varied and reached 54.450 ms and 77.191 ms respectively. The measurements
check the existing budgets and do not establish a speedup.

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
