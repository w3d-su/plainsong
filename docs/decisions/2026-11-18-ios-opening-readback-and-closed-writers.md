# Serialize iOS opening readbacks and release closed writers

A UIDocument provider can report a file change after `open` or `create` has captured its
first snapshot but before the store publishes the session. The store finishes a coordinated
readback for each reported change before installing that first session, so neither the first
opener nor a coalesced opener can overwrite bytes the provider already reported. It makes at
most three such reads. A file that another device or tool keeps writing reports a change
during every read, so after the third the store publishes the last bytes it read and starts
an ordinary external observation for the unread notice. That observation is a write barrier:
the session stays read-only until a later read matches it or the editor installs a Reload.
It still verifies the open, so if it fails before the session changes or another fence
supersedes it, the snapshot is an untouched opening snapshot, as after a failed readback.

If the readback fails, the last verified bytes remain an untouched read-only snapshot. An
unedited snapshot may close without a recovery copy because closing it cannot discard user
work. Close does not wait for a permission-verification read that is still probing such a
snapshot; once provider close succeeds, that probe is cancelled. If provider close itself fails,
the probe remains active so the still-open snapshot can recover write access. A later external
read matching those bytes, or a Reload accepted by the editor, restores write access from the
provider's current permission. Permission notices that arrive during opening readback replace
the initial open result at installation. If that readback fails, a writable notice received
before installation is deferred like a queued change notice and starts one verification read
after the session is published. If the readback succeeds, the notice supplies only the initial
permission and does not reread bytes by itself.

A snapshot that is fenced again (its file deleted or moved, or a version conflict) is no
longer untouched, so close retains it as a recovery draft: for a deleted file that copy is
the only one. A read that finds no file counts as that deletion even before the file
presenter reports it, because the coordinated read can see the missing path first: a
`notFound` readback or verification never leaves an untouched snapshot, and it ends one an
earlier transient failure left. Close does not wait for issued reads of a fenced document unless it holds a
Reload proposal. Only the verification read of an untouched snapshot can lift a fence, so
another read cannot change whether a fenced document is retained, and an offline provider
could hold such a read until its coordination timeout. A held proposal still waits, because
a newer read can retire it before the close replays it.

A write whose outcome is indeterminate invalidates the saved baseline. Undoing back to the
previous text is not proof that the provider stored those bytes, so the document stays dirty
and fenced until fresh provider bytes are read. Background recovery checkpoints live text
when a different snapshot is still in flight.

Closing a document releases its session, writer, leases, and file-handler closure. The store
keeps only the terminal access generation for the 128 most recent closed identities so a
scene can query or repeat retirement without retaining document contents. Older or unknown
identities are indistinguishable and retirement for them is a no-op.

Alternatives:
- Block opening until every transient provider read succeeds: one offline or unavailable
  provider can keep the document UI from opening even though a verified snapshot exists.
- Read until no notice arrives during a readback: a provider that keeps reporting changes
  holds the open, every coalesced opener and any replacement retirement indefinitely.
- Keep a re-fenced snapshot untouched: closing a deleted file's snapshot would then discard
  the only copy of its text.
- Retain every closed writer and session: preserves exact history but leaks text and provider
  objects for documents the user already closed.
- Treat an indeterminate write as saved when Undo returns to the old text: can acknowledge
  bytes the provider never committed.
