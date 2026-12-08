# A text edit from the preview is admitted by the document's version, not by the latest render

The checkbox write-back accepts a message only from the latest render Swift submitted. A
text edit cannot use that rule. Swift renders about 150 ms after every change, so while
someone types in the preview the next keystroke is usually planned on a render older than
the newest one submitted, and it would be dropped.

Protocol 10 therefore sends each edit as part of a chain: the render and document version
the chain started from, the edit's place in the chain, a UTF-16 range of the source after
the chain's earlier edits, and the text that range holds. `PreviewTextEditChain` admits an
edit only when the document's version is exactly the one the chain's last applied edit
produced, or the starting render's for the first edit. Any other change (the editor, undo,
a reload) moves the version, so the chain's next edit is refused. The render must be one
submitted for the document now shown, because versions restart with each document. The
editor then checks that the range holds the expected text before it writes.

A refused edit ends its chain: later edits were planned on it. Swift renders the document
again, and a render says which edit of which chain its text is the result of. A render
without that name carries a change the preview did not make, and the preview's editing
session ends on it.

Alternatives: the checkbox rule (drops keystrokes typed within a render's delay). Waiting
in JavaScript for the render of each edit before planning the next (typing would lag by
the debounce and the render). Comparing the whole source text on each edit instead of
versions (a megabyte across the bridge per keystroke). Rebasing an edit planned on stale
text in Swift (the edit was verified against the source the preview had; moving it means
planning in two places).
