# Completion during consecutive edits

On December 15, 2026 we gave the editor coordinator responsibility for
closing suggestions on selection changes. STTextView 2.4.1 normally makes
that decision from the current keyboard event. That closes the window for
digits, punctuation and programmatic typing even when a refresh is due.

An approved trigger invalidates the old items and keeps the window available.
Native input schedules the query after the text change. Paired insertion
waits for the editing behavior to put the caret inside the pair. The queued
trigger and the background query both count as pending work, so another
character can replace either one before the window becomes visible.
Moving the caret independently, entering composition, dismissing suggestions,
replacing the source or leaving the document cancels the work. Request
identity still guards insertion if an old row remains visible during a refresh.

For an editor with a current document contract we reuse its installed
snapshot. A SwiftUI binding alone can change independently of the buffer.
Without proof of synchronization the view supplies the text. This keeps a
full document comparison and an extra native copy off the input path.
