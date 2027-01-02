# Would we build Plainsong the same way again?

A review of the technical approach with no limit on effort, on 2026-12-31. It uses measurements
that the project already has and names the ones that are missing. Nothing here is decided. Each
recommendation that changes a rule or a dependency needs the owner.

## Short answer

Keep the three large choices: a native shell, TextKit 2 through STTextView, and a preview in one
`WKWebView`. None of them is what makes the app slow or large. Change three smaller things: how
state reaches the window, who owns the text view's drawing, and how many copies of the file safety
rules exist.

- **Speed:** 100 times for the whole app is not possible. A plain system text view already needs
  most of the time that Plainsong needs to put a key on the screen. Single paths did gain that much:
  Find after a change of option, and preview edits in a document with link definitions.
- **Size:** half of the code cannot go without losing features. The overhaul has 26% fewer lines of
  source code than `main`, but only 2% less code.
- **The overhaul:** do not merge it as one change. Move its measured gains and the fixes to `main` in
  small PRs.

## Where the time goes

| What the user waits for | Now | Floor or target | Possible gain |
|---|---:|---:|---:|
| A key until it is on the screen, 120 Hz | 27–31 ms | 22.6 ms for a plain `NSTextView` | about 1.3 times |
| First key after an autosave, folder open | 19 ms | 8–9 ms, a plain key | about 2 times |
| Parsing what is visible after a key, 130 KB document | 3.2 ms on `main` | 1.2 ms measured | 2.7 times |
| A key while the Find bar is open | 38–49 ms | 13–15 ms with the finished repair | about 3 times |
| Find in 1 MB after a change of option | 157–233 ms on `main`, 150 of them a fixed wait | 0.4–2 ms measured | over 100 times |
| Find in 1 MB while typing the query | the same | 150 ms, the wait is wanted | about 1.3 times |
| Search 2,000 files | 340–360 ms on `main` | 38 ms measured on the overhaul | 9 times |
| Preview edit, 100 KB with one link definition | 43.8 ms on `main` | 0.25 ms measured | 175 times |
| Preview edit, 100 KB with footnotes | 46–53 ms on `main` | 0.2 ms measured | over 200 times |
| Preview edit, 100 KB without definitions | 3.8 ms on `main` | 0.16 ms measured | 24 times |

The first row compares runs of an external probe on 2026-12-09. The preview rows are render time in
Node, without the DOM patch and the 150 ms debounce.

## How much smaller the overhaul really is

Swift sources of the app and packages, without tests, against `main` at
`b66d5362`, counted again on 2027-01-02 at `0a467077`. A token is a name, number, string or sign, so
it does not depend on the layout.

| | `main` | Overhaul | Change |
|---|---:|---:|---:|
| Files | 676 | 339 | −50% |
| Lines of code | 98,537 | 73,061 | −26% |
| Tokens | 556,552 | 547,646 | −2% |
| Comment lines, as the overhaul left them | 8,218 | 1,450 | −82% |
| Comment lines, after putting back those that still hold | | 5,478 | −33% |

- Most of the smaller line count is denser layout: fewer line breaks, several names in one `let`, small
  files merged.
- `WorkspaceKit` and `AppIOS` have slightly more code than on `main`. The preview's TypeScript has 36%
  more tokens, because of its second Markdown parser and of footnotes in segments.
- The deleted comments held the reasons for rules about file safety, input methods and undo. About 3,800
  lines are back. Three reviewers compared each block with the present code and corrected or removed
  about 60. They also found two rules that the iOS code had dropped. Both are restored.
- An audit confirmed 33 behavior problems while all package tests passed. Most were behaviors that the
  overhaul had lost, and a few exist on `main` too. 31 are fixed. The other two are one question for the
  owner: whether saving keeps a byte order mark at the start of a file, which `main` drops as well.
  The work on footnotes found two more, also fixed: the preview could jump when its width changed after
  lines were added, and an escaped NUL in an MDX attribute could stand for a number.
- The Swift packages were then run against `main` on several hundred thousand random edits, completions
  and documents. That found several more regressions under green tests, all fixed, and one bug that
  `main` has: **after scrolling, a nested list whose parent is off screen is colored as code** and
  loses its folds. In 718 real Markdown files `main` colors 560 of 24,851 viewports wrongly, the new
  version 105. This fix is small and stands alone, so it is a good early PR.
- The file layer was compared last: 1,200 random folders each for the tree, search and file operations, and
  20,000 paths. The remaining differences are all intended. This and the reviews before it found about 20
  more problems, half of them on `main` too. The main ones there: a CRLF `.gitignore` ignores nothing, unsaved
  text is lost when the file is opened again through another folder, a link in a diagram does nothing,
  and opening a file that another window's folder holds closes this window's folder and then fails.
- The last review rounds were about two windows that share a document. A recovery copy could be offered in a
  window that had just closed it, lose its banner, or hide behind another one. Eight cases are fixed,
  each with a test that failed before.
- SwiftLint finds 113 problems in the product code with every `swiftlint:disable` comment removed, against
  336 on `main`. 27 files are still a little over 400 lines, the longest with 463.
- The audit also confirmed 11 slow paths. Three are fixed: link definitions and footnotes, the
  wait after a change of a Find option, and the previews that Find built for nothing. The rest is in the table at the end or small.

So the overhaul is mainly a different layout with some real improvements inside. That does not justify
the risk and the review of one large merge.

## The choices, one by one

**SwiftUI shell with AppKit where it matters: keep, but narrow what publishes.** The worst stalls
came from `AppState` re-sending every change of its containers, so that one small change evaluated
the whole window (20–40 ms). Moving search results, dirty state and Save into their own stores
removed most of it. Three publishers still go through `AppState`: the file tree after each folder
read, the completion workspace after a heading changes, and Find while its bar is open. Give each
its own observable that only its views observe. With `@Observable` a view would depend on the
properties it reads instead of the whole object, and this kind of bug would mostly disappear. The
deployment target (macOS 14) allows it. It should follow the three stores, not replace them, because
the hosted tests count `objectWillChange` today.

**STTextView: keep, but own a patched copy or land two changes upstream.** Version 2.4.1 redraws every
visible paragraph after each layout, and it treats the caret at the end of the document as off
screen. The prototype in the December audit brought a plain key from 11.1 to 8.7 ms and halved the
work with the matching EditorKit change. Raw `NSTextView` would mean writing the gutter, completion
and many-caret editing again for the same 2 ms. A text engine of our own would also have to handle
Zhuyin composition, VoiceOver and drag and drop, which is where most past editor bugs were.

**WKWebView preview: keep.** It gives KaTeX, Mermaid and MDX placeholders with one renderer for
preview and export. Its cost is outside the typing path. Rendering in segments makes the size of the
document almost irrelevant, also with link definitions and footnotes. What still parses as a whole on
every edit is one very long table or list, and MDX that does not parse.

**A second, hand-written Markdown parser in the preview: accept only with proof.** The overhaul added a
fast path for simple Markdown, which now serves MDX too. The first preview is about 3 times as fast. As
the overhaul left it, it also changed how loose lists, some tables, fences and emphasis next to CJK
punctuation look; that is repaired. Two parsers for one language drift apart. It may stay only while a
differential test against the full parser runs in the suite, and any input it is unsure about must go to
the full parser.

**File safety layer: keep the guarantees, reduce the forms.** Anchored descriptors, atomic swaps and
recovery records are most of WorkspaceKit and of App. They are why no confirmed finding of this audit
on the Mac overwrote a foreign file. The size comes from writing the same protocol separately for
create, rename, move, Trash and Save As. One operation type with a declared plan, commit, proof and
recovery step would let the five share a runner. This is the largest honest reduction left and the
riskiest one. It should be done one operation at a time, with the fault-injection tests of `main`
unchanged.

**Two platforms with separate workspace layers: keep separate.** iOS goes through
`UIDocument` and file coordination, macOS through descriptors. They share pure code in
WorkspaceCore. Joining them would add conditions rather than remove code.

## What we would do differently from the start

1. Give every view model a narrow publisher, and test how often a window is evaluated per action.
2. Write the reference implementation of a parser or matcher first and test each fast version against it.
3. Count code in tokens. Joining statements with semicolons and deleting comments made a later step of
   the overhaul's `App` folder look 60% smaller than `main` when it was 21% smaller, and it became harder
   to review.
4. Rewrite one package at a time on top of `main`. The large rewrite passed every package test and
   had still lost dozens of behaviors, because the tests were written for the old structure.

## Recommended order

| Step | Gain | Risk | Needs |
|---|---|---|---|
| Land the fixes for problems that `main` has too | correctness | low | review |
| Land the preview segments, the folder search and Find as separate PRs | 9 to over 100 times on those paths | low | review |
| Land the finished repair for the open Find bar | 3 times per key there | low | the owner's word, it is on its own branch |
| Give tree, completion and Find their own stores | up to 40 ms once per save | medium | Release typing comparison |
| Patch STTextView | 2 to 3 ms per key | medium | a decision on fork or upstream (CLA) |
| One runner for file operations | several thousand lines | high | one operation per PR |
