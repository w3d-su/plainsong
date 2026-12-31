# Does the selection stay where an editor jump put it?

- Date: 2026-12-26 (UTC+8)
- Builds: `main` is `b9798dca`. `branch` is the same commit with this change. `trace` is `branch` with
  `late-reads.patch`, which logs every update that reads an old selection. All are Release builds, signed
  under their own bundle identifier.
- Environment: Apple M1 Pro, macOS 27.0 (26A428), Xcode 27.0 (27A5194q). The Mac was in use.
- Rule and gate: `project-reference.md` §6.1 and [gate F3](../../editor-find-gates.md).

## The fault

A jump is applied in `updateNSView`. The selection binding may not be written there, so the write waits
for the next main turn. The shipped app updates the window two or more times per publish, and on main
two things then put the old selection back:

1. **Before the write.** The next update dropped the waiting write, read the old selection from the
   binding and set it again.
2. **After the write.** In some launches the App scene updated the window
   (`AppKitWindowController.updateRootHost`) about 3 ms after the write, and that update still read the
   old selection. The next update then read the new one, so on main the jump mostly came back.

A first version of the change only covered 1. It passed the EditorKit tests and every step that uses menu
commands. With key presses, in launches with 2, it lost jumps that main kept.

## Results

The jump was kept after a step, in launches side by side:

| Step | main | branch | trace |
| --- | ---: | ---: | ---: |
| find: type 寫 | 1 of 4 | 4 of 4 | 4 of 4 |
| find: type 作 | 1 of 4 | 4 of 4 | 4 of 4 |
| find: Return | 1 of 4 | 4 of 4 | 4 of 4 |
| find: Return (2) | 1 of 4 | 4 of 4 | 4 of 4 |
| find: ⌘G | 1 of 4 | 4 of 4 | 4 of 4 |
| find: ⌘G (2) | 1 of 4 | 4 of 4 | 4 of 4 |
| find: ⇧⌘G | 1 of 4 | 4 of 4 | 4 of 4 |
| find: Replace | 1 of 4 | 4 of 4 | 4 of 4 |
| find: Replace (2) | 1 of 4 | 4 of 4 | 4 of 4 |
| find: Replace (3) | 1 of 4 | 4 of 4 | 4 of 4 |
| find: ⌘G, bar closed | 1 of 4 | 4 of 4 | 4 of 4 |
| find: ⌘G, bar closed (2) | 1 of 4 | 4 of 4 | 4 of 4 |
| focus: type 寫作 | 0 of 8 | 8 of 8 | 8 of 8 |
| focus: field, open, menu ⌘G | 0 of 8 | 8 of 8 | 8 of 8 |
| focus: field, open, key ⌘G | 8 of 8 | 8 of 8 | 8 of 8 |
| focus: field, open, key ⌘G (2) | 8 of 8 | 8 of 8 | 8 of 8 |
| focus: field, open, key ⇧⌘G | 8 of 8 | 8 of 8 | 8 of 8 |
| focus: editor, open, menu ⌘G | 0 of 8 | 8 of 8 | 8 of 8 |
| focus: editor, open, menu ⌘G (2) | 0 of 8 | 8 of 8 | 8 of 8 |
| focus: editor, open, key ⌘G | 8 of 8 | 8 of 8 | 8 of 8 |
| focus: editor, open, key ⌘G (2) | 8 of 8 | 8 of 8 | 8 of 8 |
| focus: editor, open, key ⇧⌘G | 8 of 8 | 8 of 8 | 8 of 8 |
| focus: editor, closed, menu ⌘G | 0 of 8 | 8 of 8 | 8 of 8 |
| focus: editor, closed, key ⌘G | 8 of 8 | 8 of 8 | 8 of 8 |
| focus: editor, closed, key ⌘G (2) | 8 of 8 | 8 of 8 | 8 of 8 |
| focus: editor, closed, key ⇧⌘G | 8 of 8 | 8 of 8 | 8 of 8 |
| sidebar: click result 5 | 3 of 4 | 4 of 4 | 4 of 4 |
| sidebar: click result 9 | 2 of 4 | 4 of 4 | 4 of 4 |
| sidebar: ↓ Return | 2 of 4 | 4 of 4 | 4 of 4 |
| sidebar: click result 2 of the other file | 0 of 4 | 4 of 4 | 4 of 4 |
| sidebar: click result 7 of the other file | 1 of 4 | 4 of 4 | 4 of 4 |
| sidebar: click result 3 of the first file | 0 of 4 | 4 of 4 | 4 of 4 |
| all | 92 of 184 | 184 of 184 | 184 of 184 |

`type`, `Return` and `Replace` work the find bar. A `key` is a ⌘G or ⇧⌘G key event, a `menu` step
performs the menu command, and so does ⌘G in `find`. `field` and `editor` say what has the keyboard, `open` and `closed` whether
the find bar is open. A Replace step counts only if that one press replaced one match and selected the
next one. The sidebar steps click a result or move to it with ↓ and Return.

In the 16 launches of `trace`, updates read an old selection 284 times: 276 times before the write and 8
times after it, in two launches (`find-2`, `focus-4`). The jump was kept each time.

## Limits

- The window is nearly transparent, never becomes key and says that it is. The key events go through the
  event queue of the app, not through the keyboard.
- Step B2 of the find bar's manual smoke also wants ⌘G and ⇧⌘G while each button of the bar has the
  focus. That needs Full Keyboard Access, a setting of the whole Mac, so it was not done here.
- The steps run 0.6 s apart. Faster repeats are covered by `EditorNavigationSelectionTests` only.

## Reproduce

`work` is an empty folder. Build and sign both versions as in
[the typing record](../../perf/2026-12-24-find-query-typing.md), and `trace` from a checkout with
`late-reads.patch` applied. Close Plainsong's own copies first, not an installed Plainsong.

```sh
evidence=docs/evidence/2026-12-26-editor-jump-selection; typing=docs/evidence/2026-12-24-find-query-typing
python3 $typing/make-fixture.py "$work"
clang -dynamiclib -fobjc-arc -O2 -mmacosx-version-min=14.0 -framework AppKit -o "$work/jump-probe.dylib" $evidence/jump-probe.m
for mode in find focus sidebar; do $evidence/run-jumps.sh "$work" $mode 4 main branch trace; done
python3 $evidence/count.py "$work/jumps"
```

The output of every launch is in `launches.tar.gz`.
