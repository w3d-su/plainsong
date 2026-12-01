# Trash stages the item under its own name inside a hidden staging folder

Seen on 2026-12-02 while fixing the Trash proof
(`2026-12-02-trash-proof-without-listing.md`): Move to Trash on `trashme.md` put
`.plainsong-trash-<uuid>` in `~/.Trash`. Finder's Trash does not show dot-prefixed names, so
the user could neither see nor restore the item, and a Put Back, if Finder recorded one,
would restore that hidden name at the workspace root.

Cause: before the recycler handoff, WorkspaceKit renamed the selected entry to a unique
hidden root-level leaf (`.plainsong-trash-<uuid>`) and passed that entry's file-reference
URL to `FileManager.trashItem`. `trashItem` names the Trash entry after the item's current
name, which was the staging name.

What changed:

- The staging plan now names a unique hidden root-level directory,
  `.plainsong-trash-<uuid>`, and the staged entry inside it under the source's literal leaf:
  `.plainsong-trash-<uuid>/trashme.md`. App journals that staged entry location, as before,
  before any namespace change (`recoveryLocation` and `cleanupState` keep their meaning: the
  slot where the staged entry may be).
- WorkspaceKit creates the directory with `mkdirat(0o700)` through the retained root
  descriptor. The call is exclusive, so a racer or an earlier attempt's retained staging is
  never adopted. It captures the directory's identity, syncs the root, and moves the entry in
  with the same identity-checked relocation, now with the staging directory as the
  destination parent. The recycler still receives the file-reference URL. Once `mkdirat` has
  run, the identity capture and the cleanup below ignore the Trash task's cancellation, since
  the namespace has already changed; an entry that cannot be identified as a directory right
  after `mkdirat` is never removed and is reported.
- Once the staged slot is proven empty (the item reached the Trash, or a failed attempt left
  it at its source), WorkspaceKit removes the directory: the entry must still be a directory
  with the captured identity, and `rmdir` removes only an empty directory. A directory that
  cannot be removed is reported through the existing Trash cleanup notice, whose text now
  names the staging folder without claiming the item reached the Trash.
- Recovery restores a staged entry from the staging directory's own authority. App's
  restore calls `WorkspaceAnchoredItemMutator.restoreIndeterminateRelocation`, which accepts
  only a leaf of its root authority; `WorkspaceAnchoredItemTrasher.retainedStagedEntryLocation`
  captures the staging directory and requires its identity to equal the directory reached
  through the workspace root's no-follow walk, and its canonical path to be that directory's
  own place under the workspace root. The journal keeps the workspace-relative path.
- After recovery has proven the item (restored to its source, or proven in the Trash), App
  removes the emptied staging directory (`removeEmptyStagingDirectory`). No identity was
  journaled for the directory, so this relies on `rmdir` refusing a non-empty directory, and
  on the staged slot being proven empty first. Only the staged location is a candidate, never
  the source: an item trashed from inside an earlier leftover staging folder has that folder as
  its parent. A removed folder's cleanup notice is dropped.
- Restart compatibility: a journal written before this change staged the entry at the
  root-level name itself. Such a location has one component, so it is restored unchanged
  and has no directory to remove.

Verification: `Scripts/check-trash-name-sandbox.sh` (manual, not in `make test`, because it
leaves two probe items in the user's Trash) signs a probe with the App's entitlements and
its own bundle ID, hands it a workspace folder through LaunchServices, and trashes a file
and a folder through the production WorkspaceKit path. On macOS 27.0 both reached
`~/.Trash` under their own names, passed `inspectExact`, and left no staging folder.
WorkspaceKit tests cover the name (including a decomposed non-ASCII name and a folder), the
exclusive directory, a directory that gained an entry, restoring from the directory, and the
legacy layout, and a Trash task cancelled while the recycler finishes. The hosted
`testTrashRecoveryLeavesTheSourceParentStagingFolderAlone` covers a source inside a leftover
staging folder, and `testTrashedItemReachesTrashUnderItsOwnNameAndLeavesNoStaging`
uses a search-only (`0o300`) Trash folder; `testCheckAgainRestoresItemFromStagingFolderAndRemovesTheFolder`
fails with `sourceChanged` when App restores from the workspace-relative staged location.

Residuals:

- Whether `FileManager.trashItem` records a Finder Put Back location was not verified: the
  Trash's `.DS_Store` is unreadable without Full Disk Access. If it does, the recorded
  location is the removed staging folder, so Put Back cannot return the item to its
  workspace path; the user can drag it back from the Trash, now that it is visible.
- An empty directory substituted for the staging directory between the identity check and
  `rmdir` can be removed. Darwin has no identity-checked `rmdir`; only an empty directory can
  be affected.
- The staging directory is at the workspace root, so a Trash still needs write access to the
  root, as it did with the single-entry layout.

Alternatives:

- Rename the entry inside the Trash after the handoff. Rejected: a second, unproven mutation
  outside the workspace, in a directory the sandbox only lets the App look up, with its own
  name collisions.
- Hand the source entry to the recycler without staging. Rejected: staging keeps the source
  slot clear and the item at an exact journaled slot while the opaque handoff runs, which the
  recovery contract depends on.
- Stage beside the source in its own parent. Rejected: it scatters hidden folders through
  the workspace and gives up the single root-level reservation; only the leaf name matters
  for the Trash.
- Switch the recycler to `NSWorkspace.recycle(_:)`. Rejected: every recycler names the
  Trash entry after the item's current name, so it would not fix the name, and the proof
  depends on the current file-reference handoff and its reported URL.
