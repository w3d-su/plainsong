# Publish a multi-range Source edit once

On December 23, 2026 (UTC), we chose to stage the native undo actions of a
multi-range command in EditorKit until App accepts its source. This covers
selection-based typing, keyboard deletion, paste, Services, external text drops,
yank and word-case commands. An IME commit still replaces one explicit range.
Cut, Edit > Delete and drags within the editor have separate command paths.

STTextView 2.4.1 chooses the ranges before editing. It replaces each range,
calls its delegate and then registers the inverse. If the writer disappears
during the first replacement, restoring App's text inside that callback leaves
the remaining ranges pointing into a potentially shorter document. Asking for
the writer again can also publish part of a command that App just refused.

The coordinator checks the writer before the command, defers source and selection
publication, and supplies a temporary undo manager through the text view delegate.
The line index still receives each native edit. After STTextView returns, the
coordinator restores the live manager and publishes the complete source. An exact
rollback discards the temporary actions and restores the selections. An accepted
edit registers one action targeting the view in the live history. Undo and Redo
replay the native group through the same writer and publication checks. Installing
different source discards invalid ranges. The single-caret path keeps native typing
coalescing and allocates no temporary manager.

STTextView checks the proposed ranges before starting a native insertion or
deletion. A single-selection Markdown helper can consume the first range and
cancel the rest. Multi-range commands therefore use native input at each range.
Thumbnail refresh, viewport reporting and pending navigation see the final
selection after acceptance or rollback. If Undo starts with registration suspended,
Foundation opens no inverse group. After rejecting input, EditorKit resumes its
own suspension at the start of Undo or Redo, before Foundation decides whether to
open that group. It leaves any caller-owned suspension in place.

TextKit can raise an invalid-location exception even for ASCII when asked for
deletion ranges with decomposition enabled. For that command, compute the
replacement for each selection first. At an insertion point, remove the last
scalar from the preceding canonically decomposed character, keeping CRLF as one
line ending. Apply the changes from the end of the source through the same
native replacement and history paths.

Counting calls to `shouldChangeText` would miss direct edits and commands that
skip a range. A group opened on the live manager would let the first registration
erase a pending Redo before App could refuse the command. Rebuilding a single large
replacement between distant carets would also rewrite untouched attributes.

The [typing gate](../release-performance.md) remains open. The [earlier probes](../perf/2026-12-21-preview-undo-writer.md)
predate these changes. Repeat the same Release workloads on the integration candidate
and baseline, and check physical key-to-screen latency and live Zhuyin composition.
