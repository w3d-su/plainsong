# While typing, the preview follows only the editor's visible top, and a preview checkbox click is a native editor edit

Owner decision, 2026-12-05. The owner reported that the preview jumped away and back on
every keystroke and deletion, and that the editor flashed on every checkbox click in the
preview. Both happened on `main`.

## Scroll sync while typing

Every selection change sent the caret's line to the preview as a `viewportChanged`
target, and the viewport observer sent the line at the editor's visible top. Typing
changes both the selection and the visible text range, so each keystroke sent two
targets. The preview keeps one `scrollToLine` in flight and runs the newest waiting line
after it, so it put the caret line at its top for a frame and then went back to the
editor's top line.

The owner chose to follow the editor's scroll only, as the iOS app already does
(`IOSTypewriterSync` takes viewport changes only). The caret-line report is removed. The
preview moves when typing scrolls the editor, at the bottom edge for example, and stays
still otherwise. The "typewriter sync" preference keeps its name and still turns scroll
sync on and off.

Alternative not taken: send only the caret line while typing, Typora-style. The preview
would then put the edited line at its top while the editor shows it lower, so the panes
would disagree whenever the caret is not on the editor's top line, and a viewport report
in the same frame would still need an order.

## Checkbox write-back

`AppState.setTaskCheckbox` replaced the whole document text. The editor then assigned its
whole source, which resets TextKit layout and every presentation attribute, and redrew
from scratch. Now App passes the click to the editor through
`EditorCommandProxy.replace(_:)`, which replaces the one state character on the Format
command path: writer preflight, then a native, undoable edit. The request names the
clicked session's editor binding and the revision the preview rendered. The editor
refuses unless it has that binding installed at that revision and still holds the
expected character there, and while it has marked text, a pending writer lease (an
asynchronous insert or unpublished source), a deferred document switch, or another edit
in progress. One editor view serves every document in a window, and while a switch is
deferred it still holds the previous document, which can have the same character at the
same offset: without the binding check the click would edit that document instead. A
refusal makes App fall back to the whole-text replacement, as it does when no editor is
mounted. The editor reports success only when App's snapshot advanced past the
pre-write revision, so a refused insert or a rejected publication also falls back. As
with single Replace, a rejected publication leaves no undo step, so the fallback write
does not follow a no-op one.

Consequences: a checkbox click is one ⌘Z step in the editor's own undo stack, apart from
typing before and after it. The click does not move focus: it stays in the preview, which
routes Undo and Redo to the editor that made the edit (project-reference.md §7.1), so ⌘Z
undoes the click right away. Moving focus to the editor on every click was not chosen,
because it would pull the user out of the preview they are reading. The
caret moves to just after the state character. STTextView scrolls to the selection after
every edit, and a caret left off screen would pull the editor, and through scroll sync the
preview, away from the line the user clicked.
