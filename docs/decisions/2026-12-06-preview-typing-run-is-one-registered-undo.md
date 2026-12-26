# A run typed in the preview is one undo action the editor registers once

The owner decided that consecutive insertions made in the preview are one undo step
(`2026-12-06-preview-text-editing-click-undo-experimental.md`, D3). STTextView joins
typing into one undo group only during its own key event, so each write with an explicit
range is a step of its own.

`EditorSourceEditTypingRun` makes the run one step without holding an undo group open. The
run's writes register no native undo. When the run's first write is applied, the run
registers a single action that removes whatever the run has inserted by the time it runs.
A later write continues the run when it replaces nothing but the end of the run's text and
the source revision is the one the run's last write left: typing on, deleting back into
the typed text, or the planner escaping the character before the caret. Any other change
starts a new step. Undo is last in, first out, so when the run's action runs every later
change has been undone and the run's range holds its text again. The removal is a native
replacement, which registers its own redo.

A change that registers no undo breaks that order: a Reload, or another document installed
in the same editor, which outlives its documents. The run therefore keeps the text it
inserted, and its action removes the range only in the document the run was typed in, with
no composition in the editor, and while the range holds exactly that text; otherwise it
does nothing. Only a write that the observed source proves applied joins or starts a run,
and a run starts only when the undo manager records its action. A run deleted back to
nothing takes its action back, so the next undo reaches the change before the run.

Alternatives: an undo group left open across the run's writes (anything else that
registers undo meanwhile, such as typing in the editor or a Replace, would join the
group, and every such path would have to close it first). Batching a run into one edit in
JavaScript (the source would lag behind the preview, and a save or a quit inside the delay
would need a flush). One step per character (what explicit-range writes do unaided, and
what the owner decided against).
