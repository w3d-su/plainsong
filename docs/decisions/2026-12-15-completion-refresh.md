# Completion during consecutive edits

On December 15, 2026 we gave the editor coordinator responsibility for
closing suggestions on selection changes. STTextView 2.4.1 normally makes
that decision from the current keyboard event. That closes the window for
digits, punctuation and programmatic typing even when a refresh is due.

Preflight can succeed even if a later delegate vetoes the edit. For native
input we remember the proposed view, range and replacement. STTextView 2.4.1
passes the same range object to `willChangeTextIn` when applying that edit.
Only a match invalidates the old items and arms the query for the subsequent
text change. Both the view and the range are held weakly. Paired insertion
waits for the editing behavior to put the caret inside the pair. The queued
trigger and the background query both count as pending work, so another
character can replace either one before the window becomes visible.
Moving the caret independently, entering composition, dismissing suggestions,
replacing the source or leaving the document cancels the work. Request
identity still guards insertion if an old row remains visible during a refresh.

A cancelled query closes the window only if it still owns the request.
The view invalidates a running query before asking STTextView to replace
its task, so cancellation of that task cannot dismiss the next query.
Selection changes and ordinary edits also close a visible list left without
an owner. STTextView creates its window controller on the first visibility
check. The view skips that check until a completion has been requested.

For an editor with a current document contract we reuse its installed
snapshot. A SwiftUI binding alone can change independently of the buffer.
Without proof of synchronization the view supplies the text. This keeps a
full document comparison and an extra native copy off the input path.
