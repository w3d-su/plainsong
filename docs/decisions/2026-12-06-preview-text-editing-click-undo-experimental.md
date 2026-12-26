# Preview text editing starts on a click, undoes a typing run in one step, and ships Experimental

On December 6, 2026, after the spikes (`2026-12-06-preview-text-editing-spikes.md`), the
owner answered the questions in `docs/preview-text-editing-design.md` §7 and asked for the
production sequence of its §6 to start. Six answers took the proposed default and are
recorded here. The two that did not are in `2026-12-06-preview-return-follows-typora.md`.

A click in editable preview text places the caret and editing starts there; the preview
gets no separate edit mode (D1). Typora works this way, and §17.12 puts Typora's behavior
first.

A run of consecutive insertions made in the preview is one undo step, as typing in the
editor is (D3). The spike showed that a source write with an explicit range does not join
the editor's typing group, so every character would be its own step. The App therefore
groups such a run on purpose.

The feature is an Experimental setting, off by default, until every gate in §5 of the
design is checked (D7). WYSIWYG is offered the same way until its release checklist is
checked (`docs/wysiwyg-release-checklist.md`).

A click on a link inside editable text opens the link, as it does today (D2). The editor's
caret does not follow an edit made in the preview (D4). The first version is the Mac app
only (D8).

Alternatives: for D1, a double click or an explicit edit mode (an extra step before each
correction, and unlike Typora). For D3, one undo step per character (it needs no grouping
code, but undoing a typed word takes one ⌘Z per character). For D7, on by default (the
input method, key and pointer behavior the spikes did not show would reach every user
before their gates are checked).
