# Capture the selection before handing completion to STTextView

STTextView 2.4.1 queues its asynchronous lookup before it reads the insertion
point. A manual request can therefore cross a caret move, edit or document
switch before the coordinator sees the first callback. The same gap exists
when a new request replaces a running query while the list is visible.

The view now keeps the coordinator's request until the delegate takes it.
Only that request may start the lookup. A new edit can replace it while
keeping the window open. A late callback for the earlier edit returns
without cancelling the replacement. The request holds the view weakly.
Rebinding, replacing the source and revoking the binding also pass the
native view to cancellation so a list without a current request closes.

Checking window visibility alone misses the queued task and can create a
window controller during ordinary typing. A flag alone can cancel a queued
lookup but cannot tell which selection should refresh. Using the existing
request identity covers both cases and keeps the flag for cancellation
when the coordinator has already discarded its request.
