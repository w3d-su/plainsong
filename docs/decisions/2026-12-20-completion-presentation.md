# Let the editor own completion until TextKit presents the rows

STTextView 2.4.1 can decline a lookup before calling either delegate when
there is no insertion point or segment frame. A queued request could then
outlive the selection and turn an ordinary overwrite into a refresh. The
completion window also listens to application key events while visible.
Rejecting an obsolete row alone still consumes Return or Tab.

The coordinator now owns manual and automatic requests from the initial
selection through background lookup. It gives the finished rows to
STTextView's synchronous delegate for one call on the main actor. Rows
left unread or a missing window mean presentation failed. Cancel the
fallback and dismiss the old window in the same turn, only while the
request still owns the editor. The view keeps the displayed kind so that
closing an MDX tag ends completion immediately while a path containing
`>` can still be filtered.

Losing first responder or key status, detachment, disabling the view and
denied writer preflight all terminate the request. The last check applies
even when the rejected snapshot already matches the text. If an input
command arrives during a refresh, the list controller forwards Return or
Tab to the focused editor when the displayed request has been superseded.
A current row still follows STTextView's normal acceptance path.

Alternatives considered

- Checking the selection alone cannot detect a missing layout frame.
  A timeout also depends on the relative scheduling of two asynchronous tasks.
- Dismissing and recreating the window for every character would lose the
  continuous list during rapid typing. Keeping the previous rows actionable
  could insert an obsolete range.
- A second application-wide key monitor would depend on installation order
  and could steal keys from other controls. The existing list controller
  already receives the relevant commands.

Supersedes the request handoff in [the queued completion decision](2026-12-16-queued-completion.md).
