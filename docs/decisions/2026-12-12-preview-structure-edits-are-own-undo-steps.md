# A structure edit made in the preview is an undo step of its own

Gate PT13 (`docs/preview-text-editing-design.md` §5) asks that each Return, Shift-Return and
Backspace that changes the blocks be one undo step. The editor joins consecutive insertions
from the preview into one step (`2026-12-06-preview-typing-run-is-one-registered-undo.md`),
and only by their ranges: a split at the end of typed text, or a hard break typed at the
end, is an insertion at the end of the run and would join it. ⌘Z would then take back the
paragraph's typing and the Return together.

The page knows which edits are structure, so it says so. `textEdited` gains `undoStep`
(protocol 12): `own` for a split, a hard break in the text, a join, a removal and a dropped
marker; `first` for the first text of an empty block and for text typed after a waiting
Shift-Return, which write the block or the break and the text in one edit; no `undoStep`
for typing. Swift passes it to the editor as `EditorSourceEditUndoGrouping`: `ownStep` ends
the typing run and starts none, `startsStep` ends the run and starts one that the typing
after it joins, and `typing` is what every edit did before. An unknown value refuses the
edit, as any malformed field does, so an older App never applies an edit it would group
wrongly.

`first` keeps the empty block's text and its block one step with the typing that follows
it: undoing a new paragraph takes the paragraph away, as undoing typing in the editor
takes a typed line away. A `first` edit that replaces text, for example when
renumbering following ordered list items, starts no run. Further typing gets
its own undo step.

Alternatives:

- **Swift infers structure from the replacement** (a line ending in it). Typing never
  writes one today, but the planner escapes and guards text at line starts, and an edit
  that removes a line ending (a join) has none in its replacement. The page already has
  the answer.
- **A separate message for structure edits.** It would duplicate `textEdited`'s fence,
  chain and refusal, for one field.
- **Break the run on a timer or on any key.** The editor would need the page's key events,
  and a Return typed quickly after text would still join.
