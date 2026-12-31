# Preview text replacement and writer retry checks

- Date: 2026-12-25
- Commit: #388 on `5fe204396bcecf4646af4f07f2ea3e20f7f161cb` with the fixes in this commit.
  The shipped `bundle.js` SHA-256 is `82b9d3463b95e91e3e12ae451651240cf06110e3f5bae6797115082f4039235e`.
- Environment: Apple M1 Pro, macOS 27.0 (26A428), Xcode 27.0 (27A5194q),
  Debug SwiftPM, Node 24.22.1, Vitest 4.1.12 and JSDOM.
- Fixture: `Fixtures/large-1mb.md`. The preview probe inserts 40 characters
  and measures the last 30 plans. The native probe handles 200 plain `a` inputs.
- Procedure: run the following focused checks serially from the repository root.

```sh
npm --prefix preview-src test -- test/text-edit- test/bundle-budget.test.ts --maxWorkers=1 --reporter=verbose --silent=false
swift test --package-path Packages/EditorKit --filter 'EditingBehaviorsSupportTests/testPlainTypingHotPathOnLargeFixtureStaysUnderFrameBudget' --disable-automatic-resolution
```

The preview planner passed its 2 ms lower-quartile check at 0.252 ms.
The median was 0.265 ms and the maximum was 0.431 ms. The native input
handler passed its 16 ms check at a maximum of 0.053 ms with no native
input mismatches. These probes measure individual operations. The
[Release typing gate](../release-performance.md) still needs a paired
keystroke-to-screen measurement.

## Focused regression checks

The original writer retry allowed native input into a different document
when a synchronous pending-source callback installed it. Revocation also
allowed preflight to succeed. EditorKit passed 69 tests covering these
cases, a return to the same binding, normal rekey, stale publication and Undo.

The first frontend run reproduced nine failures across scalar replacements,
composition, paste and immediate deletion. The final run passed 236 tests
in 13 files. PreviewKit passed 50 tests against the rebuilt page and
controller, including rejection of stale edits across disable and re-enable.

WKWebView discarded the transfer supplied to the synthetic InputEvent
constructor. Before the clipboard fix this deleted the selection and created
an extra edit. The hosted tests now cover both an event without text and
one with a readable transfer attached explicitly. They use native marked
text and keyboard events for composition and Backspace. System clipboard
commands and the physical Zhuyin candidate window remain unverified.
