# Spike text-only editing in the preview pane; WYSIWYG stays on TextKit 2

On December 6, 2026, the owner asked for the text in the preview pane to be editable. Until
now the preview wrote back to the source only when a task checkbox was toggled, and
`project-reference.md` §13 and `docs/wysiwyg-design.md` §1 rule out `contentEditable` and
any web-based editor. Asked to choose, the owner picked text-only editing in the preview
and spikes before implementation.

The §13 rule is about WYSIWYG and keeps governing it: the editor stays on TextKit 2. The
preview may get an editing session limited to the text of one block at a time, in which
the source stays the only model and every change is a verified source range, if the gates
in `docs/preview-text-editing-design.md` pass. The spikes for the three named risks
(marked text, undo, mapping shown text to source offsets) ran the same day and are
recorded there with a GO recommendation for a gated production sequence behind an
off-by-default setting. The prototypes are a module the preview bundle does not import and
tests in PreviewKit and EditorKit. No app behavior, bridge message or `PROTOCOL_VERSION`
changed.

Alternatives: a double click in the preview that moves the editor's caret to the matching
source (no web editing, but the text is still edited on the left; the owner wanted to type
in the preview). WYSIWYG mode (it already edits rendered text, in the editor pane). Full
rich-text editing in the preview (it needs HTML-to-Markdown serialization, which rewrites
the author's source formatting and makes the DOM a second model). Implementing the first
version directly (the owner chose spikes first, as Phase 2 did, because Zhuyin composition
and undo could each have ruled the approach out).
