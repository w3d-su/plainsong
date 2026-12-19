# End a completion session when the editor loses control of input

On December 15, 2026 we changed how the editor hands a refreshed list to
STTextView 2.4.1. This extends the [rapid typing decision](2026-12-15-completion-refresh.md).
The native completion view monitors key events across the application while
visible. Leaving a stale list on screen can consume Return, Tab, Escape and
the arrow keys even when a different control owns focus.

The coordinator clears its queued trigger when the trigger fires. It runs
the query off the main actor and checks the request identity, selection,
composition and focus again before offering the results. The synchronous
delegate consumes the prepared values during `complete(_:)`. If the view
cannot find an insertion point or its layout frame, the values remain
unclaimed. The coordinator then closes that session in the same turn.
Manual requests still use the asynchronous delegate and share the query
and cancellation logic. A superseded query cannot close its successor.

An edit that fails writer preflight clears the pending refresh. Backspace
at the caret refreshes the shorter prefix. A closing parenthesis or a
component's closing angle bracket releases the keyboard immediately.
The text view cancels native work when it resigns first responder, loses
its key window or detaches. This also covers a native task that has yet to
call either delegate.

Waiting for the asynchronous delegate alone left a completed trigger
armed whenever STTextView dropped a request. A timeout or an extra yield
would make correctness depend on scheduling. Closing and reopening the
window on every character would bring back the rapid-typing dismissal
that the earlier change fixed.
